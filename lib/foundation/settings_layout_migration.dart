/// 18 计划（设置槽位 185 → 227）+ 57 计划（227 → **231**）+ 101 计划（231 → **232**）
/// + 108 计划（232 → **233**）的**布局迁移模块**：判读 / 备份 / 盖章 / 阻断。
///
/// ## 当前布局（108 计划起，先读这里）
///
/// 当前盘 = **233 项 + 版本章 `'4'`**（[kCurrentSettingsLayoutVersion]）：
/// 0..225 由 90 条真映射搬值、226 是版本槽（固定 226，不随扩展后移）、
/// 227..230 是「操作队列通知」扩展槽、231 是源仓库地址、232 是自定源显示顺序
/// （后两者默认 `''` / `'[]'`）。
///
/// 判读只按「原始长度 + 226 版本章」：
/// * `≤185` / `186`：旧布局 → 真映射搬值 + 盖 `'4'`；
/// * `227 + 'a1'`：阶段一恒等过渡盘 → 真映射重排 + 盖 `'4'`；
/// * `227 + '1'`：18 计划**旧最终布局**（[kSettingsLayoutPreviousSlotCount]）→
///   复制 0..225 + 盖 `'4'` + 扩展槽取默认值（[kSettingsLayoutVersionV1]）；
/// * `231 + '2'`：57 计划布局 → 复制 0..230 + 盖 `'4'` + 231/232 取默认值；
/// * `232 + '3'`：101 计划布局 → 复制 0..231 + 盖 `'4'` + 232 取默认值；
/// * `233 + '4'`：当前布局 → 磁盘幂等跳过 / 镜像为源原样写盘；
/// * `227/231/232 + ''`、`232/233 + 其它章`、187..226、**228..230**、>233：阻断留证。
///
/// ## 这个模块是什么、什么时候运行（先读这里）
///
/// [prepareSettingsLayout] 是**冷启动读设置之前**的唯一布局准备步骤。计划 §6.7
/// 要求它运行在 `App.init()` 之后、`Appdata.readSettings()` 的**第一行**（早于
/// `_ensureCurrentSettingsLength`、`ensureSettingsReady` 与任何 `updateSettings` /
/// 归一化写回 / 协调器提交）。GUI 与 headless 共用 `readSettings`，所以全项目
/// 只此一处接线。
///
/// **为什么必须这么早**：现有冷读会把短盘补齐到当前默认长度（`readSettings`
/// 的 `min(st.length, settings.length)` 拷贝 + `_ensureCurrentSettingsLength`），
/// 补齐后的数组结构上「看起来就是 233 项」。一旦先补齐再判读，**原始长度**与
/// **226 版本章**这两个唯一可靠判据就被掩盖：旧盘会被静默当成新布局，95..184
/// 的旧值留在会被新常量错读的位置。因此判读只允许看磁盘**原始**文件，补齐与
/// 归一化必须发生在迁移完成之后。
///
/// **为什么失败就阻断、绝不猜**：往错布局写值是不可逆的数据损坏（例如把旧 132
/// 的提示词模板写进新布局的阅读器预留槽），而阻断只是回到既有的「冷读失败」
/// 路径（计划不新增重置 UI）。在两种后果之间，一律选「宁可卡住也不猜」
/// （计划 §6.7 失败阻断、§6.2 补充规则 ⑥）。
///
/// ## 与 `settings_layout_map.dart` 的分工
///
/// [kSettingsSlotCount] / [kSettingsLayoutVersionSlot] / 版本章常量 /
/// [kSettingsLayoutPrefixLength] / 旧布局与旧最终布局长度 / [kOldToNewSettingsSlot] /
/// [settingsPackageCoversNewSlot] 都是 map 文件的**唯一真相**，本模块只消费、
/// 不复制。18 计划已把恒等表整体替换成设计稿 §3 的真映射（计划 §6.3 步骤 2.1），
/// 本模块的「搬值」因此是**真重排**：90 个旧槽按表落到新索引。判读 / 备份 /
/// 阻断 / 幂等骨架自阶段一起未变——这正是计划 M2 把「机制」与「映射」拆开
/// 落地的原因。57 / 101 / 108 计划只在末尾追加扩展槽（227..232）并升章，
/// 不碰 90 条映射与 14 段：因此本模块新增的只是「上一轮当前布局」的升级分支
/// （[_upgradePreviousFinalLayout] / [_upgradeV2Layout] / [_upgradeV3Layout]），
/// 其余分支只换目标长度与版本章。
///
/// 步骤 2.4 起本模块还承载**备份导入的判读与搬值纯函数**
/// （[inspectSettingsPackageLayout] / [mapImportedSettingsToCurrentLayout] /
/// [mapLegacySettingsToCurrentLayout]）：§6.2 判读表在迁移与导入之间只有一份
/// 实现，导入侧（`user_data_transfer.dart`）只负责接线与写 patch。
///
/// ## 阶段进度（计划 §6.0 / §6.1，M1 / M2；57 计划 §7 B）
///
/// 阶段一曾用「227 项、但旧值 95..184 仍在原位」的恒等布局 + 过渡章 `'a1'`。
/// 阶段二把 [kOldToNewSettingsSlot] 换成真映射、`base.dart` 默认数组同步搬值、
/// 全部高区常量改值，因此「旧布局 → 当前布局」的搬值是真重排：90 个旧槽按表
/// 落到新索引，不再假设「原位保留」。本模块只做「判读 + 备份 + 查表搬值 +
/// 盖章 + 原子写 + 幂等 + 阻断」。**阶段一过渡盘（227 + `'a1'`）必须被本模块
/// 升级成 233 + `'4'`**：这是阶段一产物的唯一升级路径，也是 A2④ 的专项回归点
/// （若把它当「已是当前布局」跳过，90 个旧值会留在旧索引被新常量静默错读）。
///
/// 57 计划新增的第三条真迁移分支是「18 计划旧最终盘（227 + `'1'`）→ 当前布局」：
/// 值已在新索引位置，只缺扩展槽，所以搬值规则是「0..225 原样复制 + 226 盖当前章 +
/// 扩展槽取基座默认值」。**不能把它当未知长度阻断**，否则现网所有 18 计划用户盘
/// 都升不上来。101 / 108 计划按同一形态各加一条「上一轮当前盘」升级分支
/// （232+'3' → 233+'4' 与 231+'2' → 233+'4'）。
///
/// ## 判读优先级（计划 §6.2 判读表 + 补充规则 ①）
///
/// 1. 磁盘 `${dataPath}/settings` 缺失或内容为空（0 字节 / `[]`）→ 才看 prefs
///    镜像 `'settings'`；
/// 2. 磁盘非空 → 必须解析成功；JSON 损坏 / 顶层非 `List` / 任一元素非 `String`
///    → **阻断留证，不回退镜像**（不回退、不覆盖、不清理镜像——镜像可能是旧
///    数据，覆盖或清理会连证据一起丢掉）；
/// 3. 判读只用**原始长度 + 226 版本章**，绝不用补齐后的 233；镜像为源时按同一张
///    表判读，并且必须写盘恢复磁盘权威——「已是当前布局幂等跳过」只适用于磁盘
///    自身（镜像落后不代表磁盘可信，见补充规则 ① 的镜像边界细则）。
///
/// ## 版本槽 226 的唯一写入者（计划 §6.2 补充规则 ⑦）
///
/// 226 是**布局版本章**而非普通设置：空串 `''` = 未盖章，`'a1'` = 阶段一恒等
/// 过渡布局（历史产物，本版升级），`'1'` = 18 计划旧最终布局（227 项，本版
/// 升级），`'2'` = 57 计划布局（231 项，本版升级），`'3'` = 101 计划布局
/// （232 项，本版升级），`'4'` = **当前布局**（233 项）。108 计划起 226 **不再
/// 位于数组末位**（227..232 是扩展槽），因此「越界」判断必须用
/// `>= kSettingsSlotCount` 并单独排除 226；本模块判读一律成对看「长度 + 章」，
/// 不按位置推断。
/// 它只允许由本模块的迁移路径写入。任何其它路径（`readSettings` /
/// `updateSettings` / 导入导出 / `_padValues` / 任何 `normalize*` / 协调器提交）
/// 一旦写它，就会把「未迁移的旧盘」静默盖成「已迁移」：下次启动按已迁移布局读取
/// 95..184，90 个值整体错位，且盘上再也看不出原布局。因此接线方还必须在普通
/// 写盘入口把 226 排除在补丁之外。
///
/// ## 写盘契约（计划 §6.7 / §6.8；57 计划 §7 B3）
///
/// * **真迁移才写备份**，且按迁移动作分名（v2/v3/v4 前缀，**不覆盖历史备份**）：
///   - 旧布局（`rawLen ≤ 185` / 186）→ 当前：`settings.pre-layout-v2.bak`；
///   - 阶段一过渡盘 `227+'a1'` → 当前：`settings.pre-layout-v2.from-a1.bak`；
///   - 旧最终盘 `227+'1'` → 当前：`settings.pre-layout-v2.from-227.bak`；
///   - 57 计划盘 `231+'2'` → 当前：`settings.pre-layout-v3.from-231.bak`；
///   - 101 计划盘 `232+'3'` → 当前：`settings.pre-layout-v4.from-232.bak`；
///   - 全新安装、以及「镜像为源恢复当前布局磁盘权威」不做映射 → **不写备份**
///     （拿默认数组 / 已就绪镜像当旧数据证据会污染恢复现场）。
/// * v1 备份（`settings.pre-layout-v1*.bak`）是 18 计划现场证据，本版**不读、
///   不写、不覆盖**，只按新名另写一份 v2 备份，避免覆盖历史证据链。
///   备份写入：同目录 `.tmp` → flush → rename → **读回校验**；备份写失败 /
///   校验失败 / 同名备份与本次源不一致 → 阻断，不迁移、不写盘、不覆盖备份；
/// * 设置数组与版本章在**同一个文件**里单次 tmp+flush+rename 写出（与协调器
///   `_writeSettingsAtomic` 语义一致，复用其 [SettingsCommitFileOps] 抽象），
///   杜绝「先数组后版本」的两步窗口；
/// * 阻断 = 不写盘、不盖章、不迁移、不删 pending、不覆盖备份、不改名留证；
///   **原文件必须保留**：它是唯一能人工恢复的现场，改名/删除都会让下一次启动
///   无从判读，也会破坏用户的旧数据证据。
///
/// ## 备份与回滚的含义（计划 §6.8）
///
/// 备份只用于**人工恢复**：回滚 = 用对应 `.bak` 覆盖 `settings` 的旧数组，
/// **不等于支持降级**。旧二进制把 233 截断成旧长度后按旧语义误读 95..184，会
/// 静默损坏标签族与多处设置，发布说明必须写明「升级后不可降级」。
///
/// ## 本模块刻意不做
///
/// * 不调用 `Appdata.readSettings`，只读原始文件；
/// * 不修改传入的 [liveSettings]（返回 [SettingsLayoutPreparation.settings] 供
///   接线方采纳为 live，全新安装时 226 已盖当前章）；
/// * 不碰协调器阻断态、不转换 journal（journal 的 v1 → v2 转换由协调器
///   `upgradeJournalToNewLayout` 承担、由 `readSettings` 在本模块完成后调用，
///   见计划 §6.3 步骤 2.5；本模块只负责设置数组的布局）；不归一化、不改任何
///   `*SettingIndex`、不做 release 构建；
/// * 导入侧只提供**判读/搬值纯函数**：不读写导入包、不写 patch、不写日志——
///   接线与告警语义（该包设置不导入、保留本机）在 `user_data_transfer.dart`。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'log.dart';
import 'settings_commit_coordinator.dart';
import 'settings_layout_map.dart';

// ── 导入侧共用：包布局判读与取值视图（计划 §6.3 步骤 2.4） ──────────────────
//
// 导入包内的 `settings` 数组与磁盘 `settings` 走**同一张判读表**（计划 §6.2
// 补充规则 ⑤）：旧布局 / 186 / `'a1'` 包先转成新布局取值视图再导入；`231+'2'` /
// `232+'3'` 包按长度原样取值、更靠后的扩展槽取基座默认值；`227+'1'` 旧最终包
// 取值时复制 0..225（扩展槽取基座默认值，正式导入的 covers 判据会让这些槽保
// 本机）；其余（损坏 / `231+非'2'` / `232+非'3'` / `233+非'4'` / `227+''` /
// 187..226 / 228..230 / 未知章）由调用方拒绝该包并告警。
// 本模块只提供**纯函数**（不读写文件、不写日志、不改 live、不写版本槽 226），
// 导入接线在 `user_data_transfer.dart`：这样 §6.2 的判读与搬值只有一份实现，
// 迁移与备份导入不会各自漂移（计划 §6.3 步骤 2.4 的 M3 要求）。

/// 导入包内 `settings` 数组的布局判读结果（迁移与备份导入共用的 §6.2 表）。
enum SettingsPackageLayout {
  /// 任意历史旧布局长度（`rawLen ≤ 185`）：值全部在旧索引位置。
  legacy,

  /// 186 盘：旧布局 + 旧索引 185 的引导完成标记（任意值，含 `''`）。
  legacyWithGuideMarker,

  /// `227 + 'a1'` 阶段一过渡布局：值仍在旧索引 95..184，223 可能带引导标记。
  transitionIdentity,

  /// `227 + '1'` 18 计划**旧最终布局**：值已在新索引位置，只缺全部扩展槽
  /// （227..232）。导入时 0..225 原样取值、扩展槽取基座默认值，正式导入的
  /// covers 判据对扩展槽返回 false → 扩展槽保持本机值。
  previousFinalLayout,

  /// `231 + '2'` 57 计划的布局：值已在新索引位置，只缺 101 / 108 计划追加的
  /// 源仓库地址槽（231）与自定源顺序槽（232）。导入时 0..230 原样取值、231/232
  /// 取基座默认值；covers 按「长度包含该下标」判定（227..230 在包内）。
  previousV2Layout,

  /// `232 + '3'` 101 计划的布局：值已在新索引位置，只缺 108 计划追加的自定源
  /// 顺序槽（232）。导入时 0..231 原样取值、232 取基座默认值；covers 按「长度
  /// 包含该下标」判定（含 231 源仓库地址槽）。
  previousV3Layout,

  /// `233 + '4'` 当前布局：值已在新索引位置，226 是版本章（导入不写它）。
  finalNewLayout,
}

/// 判读导入包内 `settings` 数组的布局；**无法证明的输入返回 `null`**。
///
/// 与磁盘判读共用 §6.2 的「原始长度 + 版本章」依据，但结果语义是导入侧：
/// 返回 `null` 表示该包设置**不导入**（调用方告警并保留本机），不是阻断启动。
/// * `rawLen ≤ 185` → [SettingsPackageLayout.legacy]；
/// * `rawLen == 186` → [SettingsPackageLayout.legacyWithGuideMarker]；
/// * `rawLen == 227` + `226 == '1'` → [SettingsPackageLayout.previousFinalLayout]；
/// * `rawLen == 227` + `226 == 'a1'` → [SettingsPackageLayout.transitionIdentity]；
/// * `rawLen == 231` + `226 == '2'` → [SettingsPackageLayout.previousV2Layout]；
/// * `rawLen == 232` + `226 == '3'` → [SettingsPackageLayout.previousV3Layout]；
/// * `rawLen == 233` + `226 == '4'` → [SettingsPackageLayout.finalNewLayout]；
/// * 其余（`231/232+''`/未知章、`227+''`、187..226、228..230、>233）→ `null`。
///
/// **所有已知章都识别，与当前构建的 [kCurrentSettingsLayoutVersion] 无关**：
/// 导入是跨版本方向兼容的入口——过渡包（`'a1'`）、18 计划旧最终包（`'1'`）、
/// 57 计划 `'2'`、101 计划 `'3'` 包必须能被本版识别并升级取值；当前包（`'4'`）
/// 必须被识别（否则同版本导出→导入 roundtrip 会失败）。五种取值规则各不相同，
/// 绝不能混同：`'a1'` 要真映射重排、`'1'` / `'2'` / `'3'` 只补扩展槽、`'4'` 原样。
SettingsPackageLayout? inspectSettingsPackageLayout(List<String> raw) {
  final length = raw.length;
  if (length == kSettingsSlotCount) {
    // 233 只认当前章：233+'1'/'2'/'3'/'a1'/'' 都是非法组合（长度与章成对判读）。
    return raw[kSettingsLayoutVersionSlot] == kCurrentSettingsLayoutVersion
        ? SettingsPackageLayout.finalNewLayout
        : null;
  }
  if (length == kSettingsLayoutV3SlotCount) {
    // 232 只认 101 计划的 `'3'`：它是上一轮的当前布局，现在降级为「旧布局」。
    return raw[kSettingsLayoutVersionSlot] == kSettingsLayoutVersionV3
        ? SettingsPackageLayout.previousV3Layout
        : null;
  }
  if (length == kSettingsLayoutV2SlotCount) {
    // 231 只认 57 计划的 `'2'`：它是更早一轮的当前布局。
    return raw[kSettingsLayoutVersionSlot] == kSettingsLayoutVersionV2
        ? SettingsPackageLayout.previousV2Layout
        : null;
  }
  if (length == kSettingsLayoutPreviousSlotCount) {
    final version = raw[kSettingsLayoutVersionSlot];
    if (version == kSettingsLayoutVersionV1) {
      return SettingsPackageLayout.previousFinalLayout;
    }
    if (version == kSettingsLayoutVersionIdentity) {
      return SettingsPackageLayout.transitionIdentity;
    }
    return null;
  }
  if (length == kSettingsLegacyWithGuideMarkerLength) {
    return SettingsPackageLayout.legacyWithGuideMarker;
  }
  if (length < kSettingsLegacyWithGuideMarkerLength) {
    return SettingsPackageLayout.legacy;
  }
  return null;
}

/// 导入包内 `settings` 数组 → **新布局取值视图**（233 项，**不写版本槽 226**）。
///
/// 只做「取值」，**不判覆盖**：包内到底有没有某一项，由原始长度 +
/// [settingsPackageCoversNewSlot] 决定（M3 的唯一判据）。返回视图只用于取值与
/// 提交，绝不能用它的长度判断「包内是否包含」。
///
/// * [base]：当前布局 233 项基座（导入侧传 `Appdata.defaultSettingsValues`）；
///   不足 233 项时按 `''` 补齐（防御），旧槽缺失项取基座值，基座不会被就地修改；
/// * `finalNewLayout`：包值已在新索引位置 → 原样返回。226 保持包内原值，但导入
///   patch 结构上永远不会包含 226（版本槽只有迁移模块能写）；
/// * `previousFinalLayout` / `previousV2Layout` / `previousV3Layout`：0..225 /
///   0..230 / 0..231 原样复制（值已在新索引位置），226 保持基座值、更靠后的
///   扩展槽取基座默认值（正式导入由 covers=false 保住本机值）；
/// * 其余布局：前缀 0..94 照抄 + 旧 95..184 按 [kOldToNewSettingsSlot] 搬；
///   186 盘另把 `raw[185]` 搬到 [kSettingsGuideCompletionSlot]；`'a1'` 过渡包
///   另保留它自己的 223（186 盘搬来的标记）。
List<String> mapImportedSettingsToCurrentLayout({
  required List<String> raw,
  required SettingsPackageLayout layout,
  required List<String> base,
}) {
  if (layout == SettingsPackageLayout.finalNewLayout) {
    return List<String>.of(raw);
  }
  if (layout == SettingsPackageLayout.previousFinalLayout ||
      layout == SettingsPackageLayout.previousV2Layout ||
      layout == SettingsPackageLayout.previousV3Layout) {
    // 18 计划旧最终布局 / 57 计划 `'2'` / 101 计划 `'3'` 布局：`copiedUntil` 之前的
    // 部分已在新索引位置，原样复制即可；**不复制 226**（版本章只有迁移模块能写，
    // 这里保留基座值）；更靠后的扩展槽是后续计划新增的，旧包里根本没有，保留基座
    // 默认值。
    final copiedUntil = switch (layout) {
      SettingsPackageLayout.previousFinalLayout => kSettingsLayoutVersionSlot,
      SettingsPackageLayout.previousV2Layout => kSettingsLayoutV2SlotCount,
      _ => kSettingsLayoutV3SlotCount,
    };
    final mapped = List<String>.of(base);
    while (mapped.length < kSettingsSlotCount) {
      mapped.add('');
    }
    for (var i = 0; i < copiedUntil && i < raw.length; i++) {
      mapped[i] = raw[i];
    }
    return mapped;
  }
  final mapped = mapLegacySettingsToCurrentLayout(
    raw: raw,
    base: base,
    withGuideMarker: layout == SettingsPackageLayout.legacyWithGuideMarker,
  );
  if (layout == SettingsPackageLayout.transitionIdentity) {
    // `'a1'` 是阶段一产物：0..184 就是旧布局内容（前缀 + 旧 95..184），223 保存
    // 着 186 盘搬来的引导标记。取值视图 = 旧布局重排 + 保留 223；185..222 与
    // 224..225 在阶段一恒为预留默认值，基座已给出同值，无需搬运。
    mapped[kSettingsGuideCompletionSlot] = raw[kSettingsGuideCompletionSlot];
  }
  return mapped;
}

/// 旧布局原始数组 → 当前布局 233 项取值视图（**不写版本槽 226**）。
///
/// 这是 §6.2 判读表「旧布局 / 186」两行的**唯一搬值实现**：迁移模块的冷启动
/// 迁移与导入侧的备份取值都调它，禁止在别处复制第二份映射逻辑（M2/M3）。
///
/// * [raw]：源数组（磁盘原始文件 / 包内 `settings`）；长度是唯一的「有哪些项」
///   依据——`oldIndex < raw.length` 才搬，包内没有的旧槽保留 [base] 的当前默认值；
/// * [base]：当前布局 233 项基座（迁移 = 冷读前的默认数组 `liveSettings`，
///   导入 = `Appdata.defaultSettingsValues`）；不足 233 项时按 `''` 补齐（防御）。
///   返回的是**新数组**，基座不会被就地修改；
/// * [withGuideMarker]：186 盘 → 把 `raw[185]`（任意值，含 `''`）搬到
///   [kSettingsGuideCompletionSlot]；新 185 是 AI 槽（旧 141 经映射搬入），
///   既不清空也不写标记；
/// * 版本槽 226 一律不写（保留 [base] 的值）：迁移模块随后盖当前章，导入永不写；
/// * 227..232（57 / 101 / 108 计划扩展槽）不在旧布局里，恒保持 [base] 的值。
///
/// 前缀 0..94 恒等照抄，旧 95..184 逐槽查 [kOldToNewSettingsSlot]；90 个旧值
/// 按表落到新索引，本函数不含任何编号知识——换表不需要改这里（这正是把映射
/// 做成表的目的）。
List<String> mapLegacySettingsToCurrentLayout({
  required List<String> raw,
  required List<String> base,
  bool withGuideMarker = false,
}) {
  final mapped = List<String>.of(base);
  while (mapped.length < kSettingsSlotCount) {
    mapped.add('');
  }

  final prefixCount = raw.length < kSettingsLayoutPrefixLength
      ? raw.length
      : kSettingsLayoutPrefixLength;
  for (var i = 0; i < prefixCount; i++) {
    mapped[i] = raw[i];
  }

  // 旧重排区 95..184：`oldIndex < rawLen` 才算「包内有该值」。上界取 185（不含）
  // ——185 及以上不是旧重排区索引；186 盘的 raw[185] 是引导标记，走下面分支，
  // 不能当成映射输入（否则会把标记当设置搬进新布局）。
  final mappedLimit = raw.length < kSettingsLegacyLayoutLength
      ? raw.length
      : kSettingsLegacyLayoutLength;
  for (var oldIndex = kSettingsLayoutPrefixLength;
      oldIndex < mappedLimit;
      oldIndex++) {
    mapped[kOldToNewSettingsSlot[oldIndex - kSettingsLayoutPrefixLength]] =
        raw[oldIndex];
  }

  if (withGuideMarker && raw.length > kSettingsLegacyLayoutLength) {
    // 计划 §6.2 / S2：`raw[185]` 的合法性归引导侧，本函数**不校验取值**——
    // `'0'`/`'1'`/`''`/脏字符串一律原样搬到 223。在这里校验会长出第二套
    // 「引导标记合法性」真相，而且「`''` = 引导未完成」本身是有效状态。
    mapped[kSettingsGuideCompletionSlot] = raw[kSettingsLegacyLayoutLength];
  }
  return mapped;
}

/// prefs 镜像键：与 `Appdata.readSettings` / 协调器 `_mirrorPrefs` 保持一致。
const String _kSettingsPrefsMirrorKey = 'settings';

/// 57 计划备份文件名：旧布局（`rawLen ≤ 185` / 186）→ 当前布局。
///
/// 57 计划把迁移目标从 227+'1' 改为 231+'2'，因此备份改名到 v2 前缀；
/// 18 计划留下的 `settings.pre-layout-v1.bak` 是历史现场证据，**不覆盖、不删除**。
/// 108 计划起目标布局是 233+'4'，但**备份名不随目标布局改名**：它标识的是
/// 「源是什么布局」（旧布局），回滚时关心的正是源长度，保持历史名称可避免同一
/// 源类型出现两份备份名。
const String _kLegacyMigrationBackupFileName = 'settings.pre-layout-v2.bak';

/// 57 计划备份文件名：阶段一过渡盘 `227+'a1'` → 当前布局。
///
/// 与上面分开命名，是因为两种迁移的**源语义不同**：这条的备份内容是阶段一产物
/// （值仍在旧索引的 227 项 a1 数组），文件名里的 `from-a1` 就是给人工回滚时
/// 判断「该用哪套布局恢复」的唯一线索；阶段一的 `settings.pre-layout-a1.bak`
/// 与 18 计划的 `settings.pre-layout-v1.from-a1.bak` 也一并保留，不覆盖。
const String _kTransitionUpgradeBackupFileName =
    'settings.pre-layout-v2.from-a1.bak';

/// 57 计划备份文件名：18 计划旧最终盘 `227+'1'` → 当前布局。
///
/// 源是 18 计划产出的 227 项 + `'1'`（值已在新索引位置、只缺扩展槽）；
/// 文件名里的 `from-227` 是人工回滚时判断「该用哪套长度恢复」的线索。
/// 同样不覆盖任何 v1 历史备份。
const String _kPreviousFinalUpgradeBackupFileName =
    'settings.pre-layout-v2.from-227.bak';

/// 101 计划备份文件名：57 计划上一轮当前盘 `231+'2'` → 当前布局。
///
/// 与 `v2` 前缀分开命名：`from-231` 明确这是「从 231 项布局升级」的备份
/// （内容是该盘的 231 项数组），人工回滚时一眼能看出该用哪套长度恢复。
/// 不覆盖、不删除任何 v1 / v2 历史备份。
const String _kV2UpgradeBackupFileName = 'settings.pre-layout-v3.from-231.bak';

/// 108 计划备份文件名：101 计划上一轮当前盘 `232+'3'` → 当前布局 `233+'4'`。
///
/// `from-232` 明确这是「从 232 项布局升级」的备份（内容是该盘的 232 项数组）。
/// 这是 108 计划布局变更的**主升级路径**（现网所有用户盘都是 232+'3'），
/// 因此备份名必须与 101 那条（from-231）区分开，否则两份不同源数组会互相
/// 判成「同名备份内容不一致」而阻断。
const String _kV3UpgradeBackupFileName = 'settings.pre-layout-v4.from-232.bak';

/// 布局判读的结果来源。
enum SettingsLayoutSource {
  /// 判读尚未得出数组来源即被阻断（数据目录不可用、live 数组非法等）。
  none,

  /// 磁盘 `${dataPath}/settings` 原始文件。
  disk,

  /// 磁盘缺失 / 为空时的 prefs 镜像 `'settings'`。
  prefsMirror,

  /// 磁盘与镜像都缺失 / 为空（全新安装）。
  freshInstall,
}

/// 阻断原因码。
///
/// 文案（[SettingsLayoutPreparation.blockReason]）面向日志，本枚举面向调用方与
/// 测试的稳定断言；两者不得互相替代。
enum SettingsLayoutBlockCode {
  /// `App.dataPath` 未就绪或显式传入的数据目录为空。
  dataPathUnavailable,

  /// 传入的 live 数组不是当前阶段的 233 默认数组。
  invalidLiveSettings,

  /// 磁盘 settings 读取抛真实 IO 异常。
  diskReadFailed,

  /// 磁盘 settings 不是合法 JSON。
  diskJsonMalformed,

  /// 磁盘 settings 顶层不是 `List`。
  diskTopLevelNotList,

  /// 磁盘 settings 存在非 `String` 元素（拒绝 `toString()` 猜值）。
  diskElementNotString,

  /// 磁盘 227/231/232 项 + 空版本章 `''`：未盖章布局（手工编辑 / 外部工具）。
  diskUnsealedLayout,

  /// 磁盘 233 项 + 未知版本章。
  diskUnknownLayoutVersion,

  /// 磁盘原始长度落在 187..226 / 228..230 或 > 233：未知 / 未来布局，不能降级写。
  diskUnsupportedLength,

  /// prefs 镜像读取失败。
  mirrorReadFailed,

  /// 镜像 227/231/232 项 + 空版本章 `''`。
  mirrorUnsealedLayout,

  /// 镜像 233 项 + 未知版本章。
  mirrorUnknownLayoutVersion,

  /// 镜像原始长度落在 187..226 / 228..230 或 > 233。
  mirrorUnsupportedLength,

  /// 迁移备份写入（含 rename）失败。
  backupWriteFailed,

  /// 迁移备份读回校验失败，或已有同名备份无法读取 / 校验。
  backupVerifyFailed,

  /// 已存在同名备份且内容与本次迁移源不一致（保留首次证据）。
  backupConflict,

  /// 迁移后 settings 原子写失败。
  settingsWriteFailed,
}

/// 一次布局准备（判读 + 可选迁移）的结果。
///
/// 这是接线方唯一需要理解的结构：
/// * [blocked] 为 false 时 [settings] 是可直接采纳为 live 的 233 项最终数组；
/// * [blocked] 为 true 时**什么都没写**（磁盘 / prefs 镜像 / 备份均保持原样），
///   接线方应立刻让 `readSettings` 抛出，并把 [toCommitException] 交给协调器的
///   永久阻断 API（计划步骤 1.4）。
class SettingsLayoutPreparation {
  const SettingsLayoutPreparation({
    required this.settings,
    required this.source,
    required this.migrated,
    required this.diskWritten,
    required this.prefsMirrorUpdated,
    this.sourceRawLength,
    this.sourceLayoutVersion,
    this.backupPath,
    this.blockCode,
    this.blockReason,
  });

  /// 最终设置数组（恒为 233 项；未阻断时 226 == [kCurrentSettingsLayoutVersion]）。
  ///
  /// 是**新数组**：接线方可以把它采纳为 live 后续就地修改；
  /// `prepareSettingsLayout` 的 `liveSettings` 入参不会被改写。
  final List<String> settings;

  /// 判读所用的源（磁盘 / 镜像 / 全新安装）。
  final SettingsLayoutSource source;

  /// 源的原始长度（未补齐），用于日志与后续 journal / 导入长度语义对照。
  final int? sourceRawLength;

  /// 源为 227 / 231 / 232 项时的版本章原文（`'a1'` / `'1'` / `'2'` / `'3'` / `''` / 未知值），否则为 null。
  final String? sourceLayoutVersion;

  /// 是否真的发生了布局语义转换并已落盘（任意一条升级分支 → 当前章）。
  final bool migrated;

  /// 本次是否写过磁盘 settings（迁移、或镜像为源恢复磁盘权威）。
  final bool diskWritten;

  /// 迁移后 prefs 镜像是否写入成功。失败**不阻断**：磁盘已是权威，镜像落后由
  /// 下一次设置提交补齐；但调用方/日志需要知道它没有同步。
  final bool prefsMirrorUpdated;

  /// 本次使用的备份路径（真迁移或备份冲突阻断时非空）。
  final String? backupPath;

  /// 阻断原因码；null 表示未阻断。
  final SettingsLayoutBlockCode? blockCode;

  /// 阻断原因（含计划条目引用，供日志原样输出）。
  final String? blockReason;

  bool get blocked => blockCode != null;

  bool get ok => !blocked;

  /// 接线方在阻断时用它把协调器置为永久阻断（`retryable: false`）。
  ///
  /// 计划步骤 1.4：阻断必须复用协调器既有 `state.blocked`，不另造标志。该异常
  /// 会同时让 `commitPatch` / `commitCapturedSnapshot` / `commitPromptTagPatch` /
  /// `readAuthoritativeSettings` / `recoverPending` / `_updateSettings` 全部受控，
  /// 保证阻断之后没有任何路径还能写设置。
  SettingsCommitException toCommitException() => SettingsCommitException(
        blockReason ?? '设置布局迁移被阻断',
        retryable: false,
      );
}

/// 判读 `${dataPath}/settings` 与 prefs 镜像，必要时把源数组转换到**当前布局**
/// （旧布局 / 186 / `'a1'` / `'1'` / `'2'` / `'3'` → 233 + `'4'`）。
///
/// 这是**纯准备步骤**：只做判读 / 备份 / 迁移 / 恢复磁盘权威，不读内存、不做
/// 归一化、不碰协调器与 journal。返回后由 `readSettings` 按既有流程继续。
///
/// ## 参数
/// * [prefs]：调用方已拿到的 `SharedPreferences` 实例。镜像读取与「迁移后重写
///   镜像」都走它，本函数不再 `getInstance()`（避免启动早期出现第二份实例语义）。
/// * [liveSettings]：当前阶段 233 项默认数组（`Appdata.settings` 冷读前状态）。
///   本函数**不改写它**，只把它当作「基座 + 缺失槽默认值」；长度不等于
///   [kSettingsSlotCount] 时直接阻断，不做补齐猜测。
/// * [dataPathOverride]：测试注入的数据目录（绝对路径）；null 时用
///   [App.dataPath]。`App.dataPath` 是 `late final`，`App.init` 之前访问会抛
///   `LateInitializationError`——这里捕获并阻断，绝不猜路径（计划步骤 1.3）。
/// * [fileOps]：物理文件操作的最小接口，默认真实 IO。测试包一层真实 IO 注入
///   故障（与 `settings_commit_coordinator_test.dart` 同一做法）；不要用内存
///   fake 替掉真实的 rename / flush 语义，否则崩溃窗口测试失去意义。
///
/// ## 返回值（[SettingsLayoutPreparation]）
/// * `settings`：最终 233 项数组；未阻断时 `settings[226] ==
///   kCurrentSettingsLayoutVersion`。**是新数组**，接线方可直接采纳为 live。
/// * `migrated`：是否真的发生「旧布局 / 186 / `'a1'` / `'1'` / `'2'` / `'3'`
///   → 233 + `'4'`」的映射迁移（此时一定写过备份与磁盘）。
/// * `diskWritten`：是否写过磁盘（迁移，或镜像为源恢复磁盘权威）。
/// * `backupPath`：真迁移使用 / 备份冲突阻断时的备份路径。
/// * `blocked` / `blockCode` / `blockReason`：阻断状态与原因（原因含计划条目
///   引用，供日志原样输出）。
/// * `source` / `sourceRawLength` / `sourceLayoutVersion`：本次判读依据（磁盘 /
///   镜像 / 全新安装、原始长度、源为 227/231/232 项时的章），便于日志与升级对账。
///
/// ## 幂等 / 可重入
/// 映射是纯函数；磁盘已是当前章（233 + `'4'`）时**跳过且不重写**；所有旧布局
/// 都只升级一次（升级后即变 233 + `'4'`）；镜像为源是例外——必须写盘恢复磁盘
/// 权威（「幂等跳过」只适用于磁盘自身）。启动早期由 `readSettings` 第一行单线程
/// 调用（计划 §6.7），本函数不建立自己的写者锁，不得在启动完成之后并发调用。
///
/// ## 抛错 vs 返回阻断
/// 所有判读 / IO 失败都收敛为**返回阻断结果**（不抛异常），因为接线方要把它
/// 转成协调器永久阻断 + `settingsReadinessError`，而不只是捕获一个异常；编程
/// 错误（例如传了非 233 的 live 数组）同样按阻断返回，调用方无需区分。阻断时
/// 保证：不写盘、不盖章、不迁移、不删 pending、不覆盖备份、不改名留证。
Future<SettingsLayoutPreparation> prepareSettingsLayout(
  SharedPreferences prefs, {
  required List<String> liveSettings,
  String? dataPathOverride,
  SettingsCommitFileOps fileOps = const IoSettingsCommitFileOps(),
}) async {
  final dataPath = _resolveDataPath(dataPathOverride);
  if (dataPath == null) {
    return _blocked(
      code: SettingsLayoutBlockCode.dataPathUnavailable,
      reason: '数据目录不可用（App.dataPath 未就绪或为空）；不猜路径、阻断留证'
          '（计划 §6.1 步骤 1.3）',
      liveSettings: liveSettings,
    );
  }
  if (liveSettings.length != kSettingsSlotCount) {
    return _blocked(
      code: SettingsLayoutBlockCode.invalidLiveSettings,
      reason: 'liveSettings 长度 ${liveSettings.length} != $kSettingsSlotCount；'
          '本阶段必须传入 233 项默认数组作为迁移基座，阻断留证（计划 §6.2 ②）',
      liveSettings: liveSettings,
    );
  }

  final settingsPath = '$dataPath/settings';
  // 备份路径按分支决定（57 计划 §7 B3 命名表）：旧布局 → `pre-layout-v2.bak`；
  // 阶段一过渡盘 → `pre-layout-v2.from-a1.bak`；旧最终盘 → `pre-layout-v2.from-227.bak`。
  // 全新安装与镜像 `'2'` 恢复磁盘权威都不产生备份，所以这里不预先拼「通用」路径。

  // ── 1. 判读磁盘（计划 §6.2 表第 1、2、3 行）───────────────────────────
  //
  // 判读依据只有「磁盘原始长度 + 226 章」，绝不能用补齐后的数组（补齐会把旧盘
  // 伪装成 233 项）。`readString` 返回 null（文件不存在）与空白内容都算「磁盘
  // 缺失 / 空」，这时才允许看镜像；文件存在且内容非空时，解析 / 结构校验失败
  // 必须阻断——**不得**回退镜像，也**不得**用 `toString()` 猜值（S1）。
  List<String>? raw;
  SettingsLayoutSource source = SettingsLayoutSource.none;

  String? diskContent;
  try {
    diskContent = await fileOps.readString(settingsPath);
  } catch (error) {
    return _blocked(
      code: SettingsLayoutBlockCode.diskReadFailed,
      reason: '读取磁盘 settings 失败：$error；阻断留证（计划 §6.2 S1）',
      liveSettings: liveSettings,
      source: SettingsLayoutSource.disk,
    );
  }

  if (diskContent != null && diskContent.trim().isNotEmpty) {
    final parsed = _parseDiskSettings(diskContent);
    if (parsed.blockCode != null) {
      return _blocked(
        code: parsed.blockCode!,
        reason: parsed.reason!,
        liveSettings: liveSettings,
        source: SettingsLayoutSource.disk,
      );
    }
    // 表第 1/2 行：`[]` 与 0 字节同属「内容为空」→ 只有空盘才允许看镜像 /
    // 全新安装。这里**不**改写磁盘：空盘首次落盘由后续 `readSettings` 的
    // `hadMissingSettings` 回写负责，避免多写一次（计划步骤 1.3 第 4 条）。
    if (parsed.values!.isNotEmpty) {
      raw = parsed.values;
      source = SettingsLayoutSource.disk;
    }
  }

  // ── 2. 磁盘缺失 / 为空时才看镜像（计划 §6.2 表第 2 行 + 补充规则 ①）─────
  //
  // 镜像边界细则：
  // * 磁盘非空且合法 → 只用磁盘，镜像落后**不读不写**（表第 2 行备注）；
  // * 磁盘损坏 → 上面已阻断，这里根本不会执行，镜像也保持原样（不清理、不
  //   覆盖证据）；
  // * 磁盘缺失或为空 → 才允许读镜像；镜像为源时必须写盘恢复磁盘权威，
  //   见下面各分支。
  if (raw == null) {
    final mirrorRead = await _readPrefsMirror(prefs);
    if (mirrorRead.blockCode != null) {
      return _blocked(
        code: mirrorRead.blockCode!,
        reason: mirrorRead.reason!,
        liveSettings: liveSettings,
      );
    }
    final mirror = mirrorRead.values;
    if (mirror == null || mirror.isEmpty) {
      // 表第 1 行（全新安装）：磁盘与镜像都缺失/为空。在 `liveSettings` 的
      // **副本**上盖当前章，不提前落盘——由后续 `readSettings` 的
      // `hadMissingSettings` 首次回写一并落盘（计划步骤 1.3 第 4 条，避免
      // 多写一次）。
      //
      // 接线（阶段一已接）：`readSettings` 必须把返回的 settings 采纳为 live
      // （或至少把 226 盖章写回 live），否则 readSettings 的补齐/归一化写盘会
      // 写出「233 + 空章」——那正是下次启动会命中的阻断态（计划 S6 / A2③）。
      final stamped = List<String>.of(liveSettings);
      stamped[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
      LogManager.addLog(
        LogLevel.info,
        'SettingsLayoutMigration',
        '全新安装：返回 233 项内存数组并盖当前章 '
            '"$kCurrentSettingsLayoutVersion"，不提前落盘（计划步骤 1.3 第 4 条）',
      );
      return SettingsLayoutPreparation(
        settings: stamped,
        source: SettingsLayoutSource.freshInstall,
        migrated: false,
        diskWritten: false,
        prefsMirrorUpdated: false,
      );
    }
    raw = mirror;
    source = SettingsLayoutSource.prefsMirror;
  }

  // ── 3. 只按「原始长度 + 226 版本章」判读（计划 §6.2 判读表 / 表行号见下）─
  //
  // 唯一分支依据（`rawLen` = 源原始长度，章节 = `raw[226]`；`[]`/0 字节已在
  // 上面按空盘处理，不会到这里）：
  //   表第 4 行 rawLen ≤ 185    → 旧布局 → 真映射搬值 + 盖当前章 + 备份 + 原子写
  //   表第 5 行 rawLen == 186   → 旧布局 + 引导标记 → 同上，并 raw[185] → 223
  //   表 `'a1'` 行 227 + `'a1'` → 阶段一恒等过渡盘 → 真映射重排 + 盖当前章 +
  //                               from-a1 备份 + 原子写
  //   表 `'1'` 行 227 + `'1'`   → 18 计划旧最终布局 → 复制 0..225 + 盖当前章 +
  //                               from-227 备份 + 原子写（57 计划新增分支）
  //   表 `'2'` 行 231 + `'2'`   → 57 计划旧当前布局 → 复制 0..230 + 盖当前章 +
  //                               from-231 备份 + 原子写（101 计划新增分支）
  //   表 `'3'` 行 232 + `'3'`   → 101 计划旧当前布局 → 复制 0..231 + 盖当前章 +
  //                               from-232 备份 + 原子写（108 计划新增分支）
  //   表 `'4'` 行 233 + `'4'`   → 当前布局 → 磁盘幂等跳过 / 镜像原样写盘
  //   表第 7 行 227/231/232 + `''`  → 未盖章（手工编辑/外部工具/绕过迁移）→ 阻断
  //   表第 8 行 233 + 其它章 → 未知版本 → 阻断
  //   表第 9 行 187..226/228..230/>233 → 未知或未来布局 → 阻断（避免降级写丢数据）
  final inspection = _inspectSettingsArray(raw);
  final sourceRawLength = raw.length;
  final sourceLayoutVersion = inspection.version;

  switch (inspection.kind) {
    // 表第 4/5 行（计划 §6.2）：任意历史长度（95/177/179/181/185）与 186 盘
    // 走同一条迁移：以当前 231 默认数组为基座、只搬「源里真有的」值、盖 `'2'`。
    // 备份按 57 计划 B3 命名（旧布局 → `settings.pre-layout-v2.bak`）。
    case _SettingsLayoutKind.oldLayout:
    case _SettingsLayoutKind.oldLayoutWithGuideMarker:
      return _migrateToCurrentLayout(
        prefs: prefs,
        fileOps: fileOps,
        dataPath: dataPath,
        settingsPath: settingsPath,
        backupPath: '$dataPath/$_kLegacyMigrationBackupFileName',
        raw: raw,
        liveSettings: liveSettings,
        source: source,
        inspection: inspection,
      );

    // 表 `227+'a1'` 行（计划 §6.2 补充规则 ④ / A2④）：阶段一恒等过渡盘必须
    // **重排升级**成 `'2'`，绝不能当「已是当前布局」跳过（否则 90 个旧值留在
    // 旧索引被新常量静默错读）。备份按 57 计划 B3（from-a1）。
    case _SettingsLayoutKind.transitionLayout:
      return _upgradeTransitionLayout(
        prefs: prefs,
        fileOps: fileOps,
        dataPath: dataPath,
        settingsPath: settingsPath,
        backupPath: '$dataPath/$_kTransitionUpgradeBackupFileName',
        raw: raw,
        liveSettings: liveSettings,
        source: source,
      );

    // 表 `227+'1'` 行（57 计划 §7 B2）：18 计划旧最终盘。值已在新索引位置，
    // 只缺扩展槽（227..232），所以「0..225 原样复制 + 226 盖当前章 +
    // 227..232 取默认值」；备份 from-227。**不能当未知长度阻断**，否则现网
    // 所有 18 计划用户盘升不上来（57 计划 §9 风险 2）。
    case _SettingsLayoutKind.previousFinalLayout:
      return _upgradePreviousFinalLayout(
        prefs: prefs,
        fileOps: fileOps,
        dataPath: dataPath,
        settingsPath: settingsPath,
        backupPath: '$dataPath/$_kPreviousFinalUpgradeBackupFileName',
        raw: raw,
        liveSettings: liveSettings,
        source: source,
      );

    // 表 `231+'2'` 行（101 计划）：57 计划上一轮当前盘。值已在新索引位置，
    // 只缺源仓库地址槽 231 与自定源顺序槽 232，所以「0..230 原样复制 + 226 盖
    // 当前章 + 231/232 取默认值」；备份 from-231。**同型风险**：不识别就会让
    // 仍停留在 57 布局的用户盘卡在启动阻断上。
    case _SettingsLayoutKind.v2Layout:
      return _upgradeV2Layout(
        prefs: prefs,
        fileOps: fileOps,
        dataPath: dataPath,
        settingsPath: settingsPath,
        backupPath: '$dataPath/$_kV2UpgradeBackupFileName',
        raw: raw,
        liveSettings: liveSettings,
        source: source,
      );

    // 表 `232+'3'` 行（108 计划）：101 计划上一轮当前盘。值已在新索引位置，
    // 只缺自定源顺序槽 232，所以「0..231 原样复制 + 226 盖当前章 + 232 取默认
    // 值」；备份 from-232。**这是本次布局变更的主升级路径**：现网所有用户盘
    // 都是 232+'3'，不识别就会全部卡在启动阻断上（与 57 计划 §9 风险 2 同型）。
    case _SettingsLayoutKind.v3Layout:
      return _upgradeV3Layout(
        prefs: prefs,
        fileOps: fileOps,
        dataPath: dataPath,
        settingsPath: settingsPath,
        backupPath: '$dataPath/$_kV3UpgradeBackupFileName',
        raw: raw,
        liveSettings: liveSettings,
        source: source,
      );

    // 表 `233+'4'` 行：当前布局。磁盘命中必须幂等跳过（不重写、不备份）；
    // 镜像命中则因「磁盘缺失/空」必须原样写盘恢复磁盘权威（见
    // `_settleCurrentLayout`）。
    case _SettingsLayoutKind.currentLayout:
      return _settleCurrentLayout(
        prefs: prefs,
        fileOps: fileOps,
        dataPath: dataPath,
        settingsPath: settingsPath,
        raw: raw,
        source: source,
      );

    // 表第 7 行：227/231/232 项但版本章 `''`（未盖章）。只可能来自手工编辑 /
    // 外部工具 / 绕过迁移的导入；无从证明值对应哪套布局，只能阻断留证。
    case _SettingsLayoutKind.unsealedLayout:
      return _blocked(
        code: source == SettingsLayoutSource.prefsMirror
            ? SettingsLayoutBlockCode.mirrorUnsealedLayout
            : SettingsLayoutBlockCode.diskUnsealedLayout,
        reason: '${_sourceLabel(source)}是 227/231/232 项但版本章为空（未盖章），可能是'
            '手工编辑 / 外部工具 / 绕过迁移的导入；阻断留证（计划 §6.2 表第 7 行）',
        liveSettings: liveSettings,
        source: source,
        sourceRawLength: sourceRawLength,
        sourceLayoutVersion: sourceLayoutVersion,
      );

    // 表第 8 行：233 项 + 非当前章的未知章 → 阻断留证。任何将来版本的新章都落在
    // 这一支（不猜语义）。
    case _SettingsLayoutKind.unknownLayoutVersion:
      return _blocked(
        code: source == SettingsLayoutSource.prefsMirror
            ? SettingsLayoutBlockCode.mirrorUnknownLayoutVersion
            : SettingsLayoutBlockCode.diskUnknownLayoutVersion,
        reason: '${_sourceLabel(source)}是 233 项但版本章为未知值 '
            '"$sourceLayoutVersion"；阻断留证（计划 §6.2 表第 8 行）',
        liveSettings: liveSettings,
        source: source,
        sourceRawLength: sourceRawLength,
        sourceLayoutVersion: sourceLayoutVersion,
      );

    // 表第 9 行：187..226 / 228..230 / >233 都不是任何已知历史版本能产生的长度
    // （旧版最长 186，18 计划 227，57 计划 231，101 计划 232，当前 233）。按
    // 未知/未来布局阻断；若用缩短的数组覆盖会直接丢数据。
    case _SettingsLayoutKind.unsupportedLength:
      return _blocked(
        code: source == SettingsLayoutSource.prefsMirror
            ? SettingsLayoutBlockCode.mirrorUnsupportedLength
            : SettingsLayoutBlockCode.diskUnsupportedLength,
        reason: '${_sourceLabel(source)}原始长度 $sourceRawLength 落在 187..226、'
            '228..230 或 > 233：不是任何已知历史布局；阻断留证、不覆盖，避免'
            '降级写丢数据（计划 §6.2 表第 9 行）',
        liveSettings: liveSettings,
        source: source,
        sourceRawLength: sourceRawLength,
      );
  }
}

// ── 分支实现 ───────────────────────────────────────────────────────────────

/// 表第 4/5 行：旧布局（`rawLen ≤ 185`，含 95/177/179/181/185 等历史真实长度）
/// 与 186 盘 → 当前布局（233 项 + `'4'`）。
///
/// 顺序不可交换：**备份 → 映射 → 盖章 → 单次原子写 → 重写镜像**。备份必须先于
/// 设置写盘完成并校验，否则一次中断就会「既没备份、又留下半迁移的盘」。
/// 备份文件名由调用方按 57 计划 B3 传入（本分支 = `settings.pre-layout-v2.bak`）。
///
/// 186 盘为什么特殊：旧引导计划把「引导完成标记」追加在旧长度 185 的位置
/// （数组长度 186，值为任意字符串含 `''`）。新布局的 185 是 AI 槽，真映射下
/// 它的值来自旧 141（`aiIndexUserOnly`），标记若留在这里会被当成 AI 设置，
/// 同时污染 AI 槽；所以把它搬到「其他/系统」段预留位
/// [kSettingsGuideCompletionSlot]（223）。新 185 只承接映射结果，本模块
/// **不清空**它（计划 §6.2 / §6.5）。
Future<SettingsLayoutPreparation> _migrateToCurrentLayout({
  required SharedPreferences prefs,
  required SettingsCommitFileOps fileOps,
  required String dataPath,
  required String settingsPath,
  required String backupPath,
  required List<String> raw,
  required List<String> liveSettings,
  required SettingsLayoutSource source,
  required _LayoutInspection inspection,
}) async {
  final withGuideMarker =
      inspection.kind == _SettingsLayoutKind.oldLayoutWithGuideMarker;
  final migrated = _buildMigratedSettings(
    raw: raw,
    base: liveSettings,
    withGuideMarker: withGuideMarker,
  );

  // 1) 备份先行（计划 §6.8）：备份失败 / 读回校验失败 / 同名备份内容不一致
  //    → 阻断，一个字节的设置都不写。备份是本模块唯一可回退的依据，不能
  //    等写完设置再补。
  final backup = await _ensurePreMigrationBackup(
    fileOps: fileOps,
    backupPath: backupPath,
    source: raw,
  );
  if (backup.blockCode != null) {
    return _blocked(
      code: backup.blockCode!,
      reason: backup.reason!,
      liveSettings: liveSettings,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: inspection.version,
      backupPath: backupPath,
    );
  }

  // 2) 数组 + 版本章单次原子写（与协调器 `_writeSettingsAtomic` 同语义）。
  try {
    await _writeSettingsAtomically(
      fileOps,
      dataPath: dataPath,
      settingsPath: settingsPath,
      values: migrated,
    );
  } catch (error) {
    return _blocked(
      code: SettingsLayoutBlockCode.settingsWriteFailed,
      reason: '迁移后 settings 原子写失败：$error；阻断留证（备份保留在 '
          '$backupPath，计划 §6.7 / §6.8）',
      liveSettings: liveSettings,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: inspection.version,
      backupPath: backupPath,
    );
  }

  // 3) 重写 prefs 镜像（计划 §6.7 第 1 步）。磁盘已是权威，镜像失败只记日志、
  //    不回滚磁盘、不阻断——阻断会要求把已经落盘的新布局再改回旧布局，风险更大。
  final mirrorUpdated = await _rewritePrefsMirror(prefs, migrated);

  LogManager.addLog(
    LogLevel.info,
    'SettingsLayoutMigration',
    '布局迁移完成：$source ${raw.length} 项'
        '${withGuideMarker ? '（186 盘，引导标记 raw[185] → $kSettingsGuideCompletionSlot）' : ''}'
        ' → 233 项 + "$kCurrentSettingsLayoutVersion"；备份：$backupPath；'
        'prefs 镜像${mirrorUpdated ? '已重写' : '未更新（下次设置提交补齐）'}',
  );

  return SettingsLayoutPreparation(
    settings: migrated,
    source: source,
    sourceRawLength: raw.length,
    sourceLayoutVersion: inspection.version,
    migrated: true,
    diskWritten: true,
    prefsMirrorUpdated: mirrorUpdated,
    backupPath: backupPath,
  );
}

/// 表 `227+'a1'` 行（计划 §6.2 补充规则 ④ / A2④）：阶段一过渡盘 → **当前布局**。
///
/// ## 这是阶段一产物唯一的升级路径
///
/// 阶段一的盘是「227 项 + 90 个旧值仍在旧索引 + 章 `'a1'`」的恒等布局。本版
/// 若把它当「已是当前布局」跳过，`*SettingIndex` 常量读到的就是旧位置的值：
/// 例如旧 132 的提示词模板会被当成新 132（阅读器预留）的取值，而真正的 AI
/// 模板槽 180 却拿到默认值——静默错读，且盘上再也看不出原布局。所以必须
/// **按 90 条真映射重排并盖当前章**，让盘面进入当前布局（233 项）。
///
/// ## 搬值规则（§6.2 表 `'a1'` 行）
///
/// 以当前 233 默认数组为基座：前缀 0..94 照抄 → 90 条真映射把 `a1[旧索引]`
/// 写到 `new[kOldToNewSettingsSlot[旧索引-95]]` → **保留 223 的引导标记**（阶段一
/// 已经把 186 盘的 `raw[185]` 搬到 223；若 `a1[223]` 非空必须带过去，不能清空，
/// 否则用户「引导已完成」的状态丢失）→ 226 = 当前章；227..232 保持基座默认值
/// （57 / 101 / 108 计划新增扩展段，a1 盘里没有）。
///
/// ## 为什么必须写备份
///
/// 这次升级是真正的布局语义转换（值的位置全变），一旦写错就不可逆；备份文件
/// 名按 57 计划 B3 为 `settings.pre-layout-v2.from-a1.bak`，内容是**升级前的
/// 227 项 a1 数组**，供人工回滚。备份失败 / 校验失败 / 同名备份内容不一致 →
/// 阻断，一个字节都不写（与旧布局迁移同一顺序与同一语义）。
/// 镜像为源的 `'a1'` 同样是真迁移（§6.2 表第 2 行要求镜像为源必须写盘恢复
/// 磁盘权威），所以同样写备份——镜像此时是用户数据的唯一副本，正是最需要备份
/// 证据的场景。
Future<SettingsLayoutPreparation> _upgradeTransitionLayout({
  required SharedPreferences prefs,
  required SettingsCommitFileOps fileOps,
  required String dataPath,
  required String settingsPath,
  required String backupPath,
  required List<String> raw,
  required List<String> liveSettings,
  required SettingsLayoutSource source,
}) async {
  final upgraded = _buildTransitionUpgradedSettings(
    raw: raw,
    base: liveSettings,
  );

  // 1) 备份先行（计划 §6.8）：失败/校验失败/同名内容不一致 → 阻断，不写设置。
  final backup = await _ensurePreMigrationBackup(
    fileOps: fileOps,
    backupPath: backupPath,
    source: raw,
  );
  if (backup.blockCode != null) {
    return _blocked(
      code: backup.blockCode!,
      reason: backup.reason!,
      liveSettings: liveSettings,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: kSettingsLayoutVersionIdentity,
      backupPath: backupPath,
    );
  }

  // 2) 数组 + 版本章单次原子写（与协调器 `_writeSettingsAtomic` 同语义）。
  try {
    await _writeSettingsAtomically(
      fileOps,
      dataPath: dataPath,
      settingsPath: settingsPath,
      values: upgraded,
    );
  } catch (error) {
    return _blocked(
      code: SettingsLayoutBlockCode.settingsWriteFailed,
      reason: '阶段一过渡盘升级时 settings 原子写失败：$error；阻断留证'
          '（备份保留在 $backupPath，计划 §6.7 / §6.8）',
      liveSettings: liveSettings,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: kSettingsLayoutVersionIdentity,
      backupPath: backupPath,
    );
  }

  // 3) 重写 prefs 镜像（计划 §6.7 第 1 步）。镜像失败只告警：磁盘已是权威。
  final mirrorUpdated = await _rewritePrefsMirror(prefs, upgraded);

  LogManager.addLog(
    LogLevel.info,
    'SettingsLayoutMigration',
    '阶段一过渡盘升级完成：$source 227 项 + "$kSettingsLayoutVersionIdentity" → '
        '233 项 + "$kCurrentSettingsLayoutVersion"（90 条真映射重排、'
        '$kSettingsGuideCompletionSlot 引导标记保留）；备份：$backupPath；'
        'prefs 镜像${mirrorUpdated ? '已重写' : '未更新（下次设置提交补齐）'}',
  );

  return SettingsLayoutPreparation(
    settings: upgraded,
    source: source,
    sourceRawLength: raw.length,
    sourceLayoutVersion: kSettingsLayoutVersionIdentity,
    migrated: true,
    diskWritten: true,
    prefsMirrorUpdated: mirrorUpdated,
    backupPath: backupPath,
  );
}

/// 表 `227+'1'` 行（57 计划 §7 B2）：18 计划**旧最终布局** → 当前布局。
///
/// ## 为什么需要这条分支
///
/// 18 计划让现网所有用户盘都变成「227 项 + `'1'`」：90 条真映射已经落位、版本
/// 章是旧章。57 计划起总长扩到 231/232/233（版本槽 226 之后追加扩展槽），若本模块
/// 不认识 227+'1'，`_inspectSettingsArray` 会把它判成 `unsupportedLength` 并
/// **阻断冷启动**——所有老用户都无法启动。所以这是方案 B 成立的关键兼容点
/// （57 计划 §9 风险 2）。
///
/// ## 搬值规则（值已在新索引位置，**不重排**）
///
/// * `0..225` 原样复制（90 条真映射在 18 计划已落盘，这里绝不能再走一次映射）；
/// * `226` 不复制源值（`'1'`），由本模块统一盖当前章——版本章只由迁移模块写；
/// * `227..232` 不复制（源里根本没有这些下标），保持 `liveSettings` 基座的
///   扩展槽默认值。
///
/// ## 顺序与备份
///
/// 与其它真迁移完全相同：**备份 → 构图 → 原子写 → 重写镜像**。备份名按 57 计划
/// B3 为 `settings.pre-layout-v2.from-227.bak`，内容是升级前的 227 项数组；
/// 备份失败 / 校验失败 / 同名内容不一致 → 阻断，一个字节都不写。
/// 镜像为源的 `227+'1'` 同样是真迁移（镜像此时是用户数据唯一副本），同样写备份。
Future<SettingsLayoutPreparation> _upgradePreviousFinalLayout({
  required SharedPreferences prefs,
  required SettingsCommitFileOps fileOps,
  required String dataPath,
  required String settingsPath,
  required String backupPath,
  required List<String> raw,
  required List<String> liveSettings,
  required SettingsLayoutSource source,
}) async {
  final upgraded = _buildPreviousFinalUpgradedSettings(
    raw: raw,
    base: liveSettings,
  );

  // 1) 备份先行（57 计划 B3 / 18 计划 §6.8）：失败/校验失败/同名内容不一致
  //    → 阻断，不写设置、不盖章。
  final backup = await _ensurePreMigrationBackup(
    fileOps: fileOps,
    backupPath: backupPath,
    source: raw,
  );
  if (backup.blockCode != null) {
    return _blocked(
      code: backup.blockCode!,
      reason: backup.reason!,
      liveSettings: liveSettings,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: kSettingsLayoutVersionV1,
      backupPath: backupPath,
    );
  }

  // 2) 数组 + 版本章单次原子写（与协调器 `_writeSettingsAtomic` 同语义）。
  try {
    await _writeSettingsAtomically(
      fileOps,
      dataPath: dataPath,
      settingsPath: settingsPath,
      values: upgraded,
    );
  } catch (error) {
    return _blocked(
      code: SettingsLayoutBlockCode.settingsWriteFailed,
      reason: '旧最终布局（227+"1"）升级时 settings 原子写失败：$error；阻断留证'
          '（备份保留在 $backupPath，计划 §6.7 / §6.8）',
      liveSettings: liveSettings,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: kSettingsLayoutVersionV1,
      backupPath: backupPath,
    );
  }

  // 3) 重写 prefs 镜像。镜像失败只告警：磁盘已是权威。
  final mirrorUpdated = await _rewritePrefsMirror(prefs, upgraded);

  LogManager.addLog(
    LogLevel.info,
    'SettingsLayoutMigration',
    '旧最终布局升级完成：$source 227 项 + "$kSettingsLayoutVersionV1" → '
        '233 项 + "$kCurrentSettingsLayoutVersion"（0..225 原样复制、'
        '扩展槽取默认值）；备份：$backupPath；'
        'prefs 镜像${mirrorUpdated ? '已重写' : '未更新（下次设置提交补齐）'}',
  );

  return SettingsLayoutPreparation(
    settings: upgraded,
    source: source,
    sourceRawLength: raw.length,
    sourceLayoutVersion: kSettingsLayoutVersionV1,
    migrated: true,
    diskWritten: true,
    prefsMirrorUpdated: mirrorUpdated,
    backupPath: backupPath,
  );
}

/// 表 `231+'2'` 行（101 计划）：57 计划的**上一轮当前布局** → 当前布局。
///
/// ## 为什么需要这条分支
///
/// 57 计划让现网所有用户盘都变成「231 项 + `'2'`」：90 条真映射已落位、操作队列
/// 通知四槽（227..230）已在用。101 计划把总长扩到 232（追加源仓库地址槽 231）、
/// 108 计划再扩到 233（追加自定源顺序槽 232），若本模块不认识 231+'2'，
/// `_inspectSettingsArray` 会把它判成 `unsupportedLength` 并**阻断冷启动**——
/// 仍停留在 57 布局的用户盘无法启动。这与 57 计划 §9 风险 2 是同型问题。
///
/// ## 搬值规则（值已在新索引位置，**不重排**）
///
/// * `0..230` 原样复制（含用户已改过的操作队列通知四槽）；
/// * `226` 不复制源值（`'2'`），由本模块统一盖当前章——版本章只由迁移模块写；
/// * `231` / `232` 不复制（源里根本没有这两个下标），保持 `liveSettings` 基座的
///   默认值（`''` = 官方源仓库 / `'[]'` = 安装顺序）。
///
/// ## 顺序与备份
///
/// 与其它真迁移完全相同：**备份 → 构图 → 原子写 → 重写镜像**。备份名
/// `settings.pre-layout-v3.from-231.bak`，内容是升级前的 231 项数组；备份失败 /
/// 校验失败 / 同名内容不一致 → 阻断，一个字节都不写。
/// 镜像是源的 231+'2' 同样是真迁移（镜像此时是用户数据唯一副本），同样写备份。
Future<SettingsLayoutPreparation> _upgradeV2Layout({
  required SharedPreferences prefs,
  required SettingsCommitFileOps fileOps,
  required String dataPath,
  required String settingsPath,
  required String backupPath,
  required List<String> raw,
  required List<String> liveSettings,
  required SettingsLayoutSource source,
}) async {
  final upgraded = _buildV2UpgradedSettings(raw: raw, base: liveSettings);

  // 1) 备份先行：失败/校验失败/同名内容不一致 → 阻断，不写设置、不盖章。
  final backup = await _ensurePreMigrationBackup(
    fileOps: fileOps,
    backupPath: backupPath,
    source: raw,
  );
  if (backup.blockCode != null) {
    return _blocked(
      code: backup.blockCode!,
      reason: backup.reason!,
      liveSettings: liveSettings,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: kSettingsLayoutVersionV2,
      backupPath: backupPath,
    );
  }

  // 2) 数组 + 版本章单次原子写（与协调器 `_writeSettingsAtomic` 同语义）。
  try {
    await _writeSettingsAtomically(
      fileOps,
      dataPath: dataPath,
      settingsPath: settingsPath,
      values: upgraded,
    );
  } catch (error) {
    return _blocked(
      code: SettingsLayoutBlockCode.settingsWriteFailed,
      reason: '57 计划布局（231+"2"）升级时 settings 原子写失败：$error；阻断留证'
          '（备份保留在 $backupPath，计划 §6.7 / §6.8）',
      liveSettings: liveSettings,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: kSettingsLayoutVersionV2,
      backupPath: backupPath,
    );
  }

  // 3) 重写 prefs 镜像。镜像失败只告警：磁盘已是权威。
  final mirrorUpdated = await _rewritePrefsMirror(prefs, upgraded);

  LogManager.addLog(
    LogLevel.info,
    'SettingsLayoutMigration',
    '57 计划布局升级完成：$source 231 项 + "$kSettingsLayoutVersionV2" → '
        '$kSettingsSlotCount 项 + "$kCurrentSettingsLayoutVersion"（0..230 原样复制、'
        '231/232 取默认值）；备份：$backupPath；'
        'prefs 镜像${mirrorUpdated ? '已重写' : '未更新（下次设置提交补齐）'}',
  );

  return SettingsLayoutPreparation(
    settings: upgraded,
    source: source,
    sourceRawLength: raw.length,
    sourceLayoutVersion: kSettingsLayoutVersionV2,
    migrated: true,
    diskWritten: true,
    prefsMirrorUpdated: mirrorUpdated,
    backupPath: backupPath,
  );
}

/// 表 `232+'3'` 行（108 计划）：101 计划的**上一轮当前布局** → 当前布局（233+'4'）。
///
/// ## 为什么需要这条分支
///
/// 101 计划让现网所有用户盘都变成「232 项 + `'3'`」：90 条真映射已落位、操作队列
/// 通知四槽、源仓库地址槽都已在用。108 计划把总长扩到 233（追加自定源显示顺序
/// 槽 232），若本模块不认识 232+'3'，`_inspectSettingsArray` 会把它判成
/// `unsupportedLength` 并**阻断冷启动**——**现网所有用户盘都是这个布局**，这是
/// 本次变更的主升级路径。与 57 计划 §9 风险 2 是同型问题。
///
/// ## 搬值规则（值已在新索引位置，**不重排**）
///
/// * `0..231` 原样复制（含用户已改过的扩展槽）；
/// * `226` 不复制源值（`'3'`），由本模块统一盖当前章——版本章只由迁移模块写；
/// * `232` 不复制（源里根本没有这个下标），保持 `liveSettings` 基座的默认值
///   （`'[]'` = 自定源按安装顺序）。
///
/// ## 顺序与备份
///
/// 与其它真迁移完全相同：**备份 → 构图 → 原子写 → 重写镜像**。备份名
/// `settings.pre-layout-v4.from-232.bak`，内容是升级前的 232 项数组；备份失败 /
/// 校验失败 / 同名内容不一致 → 阻断，一个字节都不写。
/// 镜像为源的 232+'3' 同样是真迁移（镜像此时是用户数据唯一副本），同样写备份。
Future<SettingsLayoutPreparation> _upgradeV3Layout({
  required SharedPreferences prefs,
  required SettingsCommitFileOps fileOps,
  required String dataPath,
  required String settingsPath,
  required String backupPath,
  required List<String> raw,
  required List<String> liveSettings,
  required SettingsLayoutSource source,
}) async {
  final upgraded = _buildV3UpgradedSettings(raw: raw, base: liveSettings);

  // 1) 备份先行：失败/校验失败/同名内容不一致 → 阻断，不写设置、不盖章。
  final backup = await _ensurePreMigrationBackup(
    fileOps: fileOps,
    backupPath: backupPath,
    source: raw,
  );
  if (backup.blockCode != null) {
    return _blocked(
      code: backup.blockCode!,
      reason: backup.reason!,
      liveSettings: liveSettings,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: kSettingsLayoutVersionV3,
      backupPath: backupPath,
    );
  }

  // 2) 数组 + 版本章单次原子写（与协调器 `_writeSettingsAtomic` 同语义）。
  try {
    await _writeSettingsAtomically(
      fileOps,
      dataPath: dataPath,
      settingsPath: settingsPath,
      values: upgraded,
    );
  } catch (error) {
    return _blocked(
      code: SettingsLayoutBlockCode.settingsWriteFailed,
      reason: '101 计划布局（232+"3"）升级时 settings 原子写失败：$error；阻断留证'
          '（备份保留在 $backupPath，计划 §6.7 / §6.8）',
      liveSettings: liveSettings,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: kSettingsLayoutVersionV3,
      backupPath: backupPath,
    );
  }

  // 3) 重写 prefs 镜像。镜像失败只告警：磁盘已是权威。
  final mirrorUpdated = await _rewritePrefsMirror(prefs, upgraded);

  LogManager.addLog(
    LogLevel.info,
    'SettingsLayoutMigration',
    '101 计划布局升级完成：$source 232 项 + "$kSettingsLayoutVersionV3" → '
        '$kSettingsSlotCount 项 + "$kCurrentSettingsLayoutVersion"（0..231 原样复制、'
        '232 取默认值）；备份：$backupPath；'
        'prefs 镜像${mirrorUpdated ? '已重写' : '未更新（下次设置提交补齐）'}',
  );

  return SettingsLayoutPreparation(
    settings: upgraded,
    source: source,
    sourceRawLength: raw.length,
    sourceLayoutVersion: kSettingsLayoutVersionV3,
    migrated: true,
    diskWritten: true,
    prefsMirrorUpdated: mirrorUpdated,
    backupPath: backupPath,
  );
}

/// 表 `233+'4'` 行：磁盘 / 镜像已是**当前布局**（233 + `'4'`）。
///
/// * 磁盘自身 → **幂等跳过**：不重写、不备份（每次启动都命中，写一遍相同内容
///   只会放大覆盖窗口）；
/// * 镜像为源 → 磁盘缺失 / 为空，内容即其自身布局：**必须原样原子写盘恢复
///   磁盘权威**，否则下次磁盘仍缺失、判读依据永远只剩一个可被清理的镜像。
///   这里不做映射、不盖章、不写备份——没有发生布局转换（§6.2 表当前行 /
///   补充规则 ①，§6.8 明确「镜像为源恢复权威不写备份」）。
Future<SettingsLayoutPreparation> _settleCurrentLayout({
  required SharedPreferences prefs,
  required SettingsCommitFileOps fileOps,
  required String dataPath,
  required String settingsPath,
  required List<String> raw,
  required SettingsLayoutSource source,
}) async {
  final copied = List<String>.of(raw);
  if (source == SettingsLayoutSource.disk) {
    LogManager.addLog(
      LogLevel.info,
      'SettingsLayoutMigration',
      '磁盘已是当前布局（233 项 + "$kCurrentSettingsLayoutVersion"），幂等跳过：'
          '不重写、不备份（计划 §6.2）',
    );
    return SettingsLayoutPreparation(
      settings: copied,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: raw[kSettingsLayoutVersionSlot],
      migrated: false,
      diskWritten: false,
      prefsMirrorUpdated: false,
    );
  }

  // 镜像为源：必须写盘恢复磁盘权威（「幂等跳过」只适用于磁盘自身）。
  try {
    await _writeSettingsAtomically(
      fileOps,
      dataPath: dataPath,
      settingsPath: settingsPath,
      values: copied,
    );
  } catch (error) {
    return _blocked(
      code: SettingsLayoutBlockCode.settingsWriteFailed,
      reason: '镜像为源恢复磁盘权威时原子写失败：$error；阻断留证（计划 §6.2 ①）',
      liveSettings: copied,
      source: source,
      sourceRawLength: raw.length,
      sourceLayoutVersion: raw[kSettingsLayoutVersionSlot],
    );
  }
  LogManager.addLog(
    LogLevel.info,
    'SettingsLayoutMigration',
    '磁盘缺失 / 为空，按 prefs 镜像（233 项 + "$kCurrentSettingsLayoutVersion"）'
        '原样写盘恢复磁盘权威；不迁移、不写备份（计划 §6.2 ① / §6.8）',
  );
  return SettingsLayoutPreparation(
    settings: copied,
    source: source,
    sourceRawLength: raw.length,
    sourceLayoutVersion: raw[kSettingsLayoutVersionSlot],
    migrated: false,
    diskWritten: true,
    prefsMirrorUpdated: false,
  );
}

// ── 判读 / 构图纯函数 ─────────────────────────────────────────────────────

enum _SettingsLayoutKind {
  oldLayout,
  oldLayoutWithGuideMarker,

  /// `227 + 'a1'`：阶段一**恒等过渡盘**（值仍在旧索引位置）。
  /// 必须重排升级为当前布局，绝不能当「已是当前布局」跳过（A2④ / M1）。
  transitionLayout,

  /// `227 + '1'`：18 计划**旧最终布局**（值已在新索引位置，只缺扩展槽 227..232）。
  /// 57 计划新增：复制 0..225 + 盖当前章 + 扩展槽取默认值。
  previousFinalLayout,

  /// `231 + '2'`：57 计划的**上一轮当前布局**（值已在新索引位置，只缺 101 / 108
  /// 计划追加的槽 231/232）。升级只需复制 0..230 + 盖当前章 + 231/232 取默认值。
  v2Layout,

  /// `232 + '3'`：101 计划的**上一轮当前布局**（值已在新索引位置，只缺 108 计划
  /// 追加的槽 232）。升级只需复制 0..231 + 盖当前章 + 232 取默认值。
  v3Layout,

  /// `233 + '4'`：**当前布局**（本版当前章）。磁盘命中幂等跳过。
  currentLayout,

  unsealedLayout,
  unknownLayoutVersion,
  unsupportedLength,
}

class _LayoutInspection {
  const _LayoutInspection(
    this.kind, {
    this.rawLength = 0,
    this.version,
  });

  final _SettingsLayoutKind kind;
  final int rawLength;
  final String? version;
}

/// 只按「原始长度 + 226 版本章」判读（计划 §6.2 判读表）。
///
/// 输入必须是通过 JSON 结构校验的 `List<String>`；空数组不应走到这里（空盘在
/// 调用方已回退镜像 / 全新安装）。这里**不看**数组补齐后的长度、也不看任何
/// 默认值是否「像」新布局——两者都能被补齐 / 编辑伪造。
_LayoutInspection _inspectSettingsArray(List<String> raw) {
  final length = raw.length;
  if (length == kSettingsSlotCount) {
    final version = raw[kSettingsLayoutVersionSlot];
    // 表 `${kSettingsSlotCount}+'${kCurrentSettingsLayoutVersion}'` 行：已是本版当前布局 → 幂等跳过。
    if (version == kCurrentSettingsLayoutVersion) {
      return _LayoutInspection(
        _SettingsLayoutKind.currentLayout,
        rawLength: length,
        version: version,
      );
    }
    // 表第 7 行：空章 = 未盖章（手工编辑 / 外部工具 / 绕过迁移）。
    if (version.isEmpty) {
      return _LayoutInspection(
        _SettingsLayoutKind.unsealedLayout,
        rawLength: length,
        version: version,
      );
    }
    // 表第 8 行：其余一切章节（含 233+'1'/'2'/'3'/'a1' 等非法组合）都是未知版本 → 阻断。
    return _LayoutInspection(
      _SettingsLayoutKind.unknownLayoutVersion,
      rawLength: length,
      version: version,
    );
  }
  if (length == kSettingsLayoutV3SlotCount) {
    final version = raw[kSettingsLayoutVersionSlot];
    // 表 `232+'3'` 行（108 计划）：101 计划的上一轮当前布局 → 本版升级为
    // 233+'4'。**不能当未知长度阻断**，否则现网所有用户都无法启动。
    if (version == kSettingsLayoutVersionV3) {
      return _LayoutInspection(
        _SettingsLayoutKind.v3Layout,
        rawLength: length,
        version: version,
      );
    }
    // 232 + 空章 = 未盖章；232 + 其它章 = 未知版本（长度与章必须成对判读）。
    if (version.isEmpty) {
      return _LayoutInspection(
        _SettingsLayoutKind.unsealedLayout,
        rawLength: length,
        version: version,
      );
    }
    return _LayoutInspection(
      _SettingsLayoutKind.unknownLayoutVersion,
      rawLength: length,
      version: version,
    );
  }
  if (length == kSettingsLayoutV2SlotCount) {
    final version = raw[kSettingsLayoutVersionSlot];
    // 表 `231+'2'` 行（101 计划）：57 计划的上一轮当前布局 → 本版升级为
    // 233+'4'。**不能当未知长度阻断**，否则停留在 57 布局的用户无法启动。
    if (version == kSettingsLayoutVersionV2) {
      return _LayoutInspection(
        _SettingsLayoutKind.v2Layout,
        rawLength: length,
        version: version,
      );
    }
    // 231 + 空章 = 未盖章；231 + 其它章 = 未知版本（长度与章必须成对判读）。
    if (version.isEmpty) {
      return _LayoutInspection(
        _SettingsLayoutKind.unsealedLayout,
        rawLength: length,
        version: version,
      );
    }
    return _LayoutInspection(
      _SettingsLayoutKind.unknownLayoutVersion,
      rawLength: length,
      version: version,
    );
  }
  if (length == kSettingsLayoutPreviousSlotCount) {
    final version = raw[kSettingsLayoutVersionSlot];
    // 表 `227+'1'` 行：18 计划旧最终布局 → 本版升级为当前布局。
    if (version == kSettingsLayoutVersionV1) {
      return _LayoutInspection(
        _SettingsLayoutKind.previousFinalLayout,
        rawLength: length,
        version: version,
      );
    }
    // 表 `227+'a1'` 行：阶段一恒等过渡盘 → 真映射重排升级。
    // 顺序上必须先认 `'a1'` 再认「未知章」，否则阶段一产物会被当未知版本阻断
    // （用户将永远升不上来）。
    if (version == kSettingsLayoutVersionIdentity) {
      return _LayoutInspection(
        _SettingsLayoutKind.transitionLayout,
        rawLength: length,
        version: version,
      );
    }
    // 227 + 空章 = 未盖章；227 + 其它章 = 未知版本。
    if (version.isEmpty) {
      return _LayoutInspection(
        _SettingsLayoutKind.unsealedLayout,
        rawLength: length,
        version: version,
      );
    }
    return _LayoutInspection(
      _SettingsLayoutKind.unknownLayoutVersion,
      rawLength: length,
      version: version,
    );
  }
  if (length == kSettingsLegacyWithGuideMarkerLength) {
    return _LayoutInspection(
      _SettingsLayoutKind.oldLayoutWithGuideMarker,
      rawLength: length,
    );
  }
  if (length <= kSettingsLegacyLayoutLength) {
    return _LayoutInspection(
      _SettingsLayoutKind.oldLayout,
      rawLength: length,
    );
  }
  // 187..226 / 228..230 / >233：不是任何已知历史布局。
  return _LayoutInspection(
    _SettingsLayoutKind.unsupportedLength,
    rawLength: length,
  );
}

/// [mapLegacySettingsToCurrentLayout] 的**迁移模块专用包装**：搬值后盖当前章。
///
/// 判读表第 4/5 行的构图规则（前缀照抄 / 只搬 `oldIndex < rawLen` / 186 标记
/// → 223 / 新 185 不清空）全部在公共纯函数里，见它的文档；这里只补上
/// 「版本章只由迁移模块写」这一步：
/// * 最后统一盖 [kCurrentSettingsLayoutVersion]——版本章**只在这里写**，绝不
///   从旧数组继承（旧数组本来就没有 226，继承只会来自被污染的内存值）；
/// * 导入侧复用同一个搬值纯函数，但**永不调用这个包装**（导入不得写 226）。
List<String> _buildMigratedSettings({
  required List<String> raw,
  required List<String> base,
  required bool withGuideMarker,
}) {
  final migrated = mapLegacySettingsToCurrentLayout(
    raw: raw,
    base: base,
    withGuideMarker: withGuideMarker,
  );
  // 版本章只由迁移模块写（计划 §6.2 补充规则 ⑦）：这里覆盖任何基座/旧数组
  // 残留值，保证输出盘上 226 恒为当前章。
  migrated[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return migrated;
}

/// `'a1'` 过渡盘 → 当前布局的搬值纯函数（表 `227+'a1'` 行的**唯一**构图实现）。
///
/// 复用 [mapLegacySettingsToCurrentLayout]：
/// * `'a1'` 的 0..94 是前缀、95..184 是旧索引位置的值——与旧布局内容一致，
///   所以前缀照抄 + 90 条真映射的规则完全适用；
/// * 它的 185 是「阶段一新增预留位」，阶段一保证了 `a1[185] == ''`；公共函数
///   的映射上界是 185（不含），因此不会把 185 当映射输入（186 盘的标记走
///   `withGuideMarker`，这里**不能**传 true，否则会重复搬一次 223）；
/// * **223 必须保留**：阶段一的 186 分支已经把 `raw[185]` 的引导完成标记搬到
///   223（与当前布局的 223 是同一个「其他/系统」预留位，§6.5）；`''` /
///   `'0'` / `'1'` / 脏值一律原样带过去，不在这里校验取值（合法性归引导侧）。
/// * 最后盖当前章——版本章只由迁移模块写（补充规则 ⑦），绝不继承 `'a1'`。
List<String> _buildTransitionUpgradedSettings({
  required List<String> raw,
  required List<String> base,
}) {
  final upgraded = mapLegacySettingsToCurrentLayout(raw: raw, base: base);
  upgraded[kSettingsGuideCompletionSlot] = raw[kSettingsGuideCompletionSlot];
  upgraded[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return upgraded;
}

/// `227+'1'` 旧最终盘 → 当前布局的搬值纯函数（57 计划 §7 B2）。
///
/// * 0..225：源值已在新索引位置（18 计划已完成 90 条真映射），**原样复制**，
///   绝不能再走一次 [kOldToNewSettingsSlot] 映射（那会二次错位）；
/// * 226：不复制源章 `'1'`，统一盖当前章——版本章只由迁移模块写（补充规则 ⑦）；
/// * 227..232：源里没有这些下标，保持 [base] 的扩展槽默认值。
List<String> _buildPreviousFinalUpgradedSettings({
  required List<String> raw,
  required List<String> base,
}) {
  final upgraded = List<String>.of(base);
  while (upgraded.length < kSettingsSlotCount) {
    upgraded.add('');
  }
  for (var i = 0; i < kSettingsLayoutVersionSlot && i < raw.length; i++) {
    upgraded[i] = raw[i];
  }
  upgraded[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return upgraded;
}

/// `231+'2'` 上一轮当前盘 → 当前布局的搬值纯函数（101 计划）。
///
/// * 0..230：源值已在新索引位置（90 条真映射 + 操作队列通知四槽都在 231 布局里），
///   **原样复制**，绝不能再走映射；
/// * 226：不复制源章 `'2'`，统一盖当前章——版本章只由迁移模块写（补充规则 ⑦）；
/// * 231 / 232：源里没有这两个下标，保持 [base] 的默认值（`''` = 官方源仓库、
///   `'[]'` = 自定源安装顺序）。
List<String> _buildV2UpgradedSettings({
  required List<String> raw,
  required List<String> base,
}) {
  final upgraded = List<String>.of(base);
  while (upgraded.length < kSettingsSlotCount) {
    upgraded.add('');
  }
  for (var i = 0; i < kSettingsLayoutV2SlotCount && i < raw.length; i++) {
    // 跳过版本槽：它必须由本模块盖章，不能从旧盘继承。
    if (i == kSettingsLayoutVersionSlot) continue;
    upgraded[i] = raw[i];
  }
  upgraded[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return upgraded;
}

/// `232+'3'` 上一轮当前盘 → 当前布局（233+'4'）的搬值纯函数（108 计划）。
///
/// * 0..231：源值已在新索引位置（90 条真映射 + 扩展段前五个槽都在 101 布局里），
///   **原样复制**，绝不能再走映射；
/// * 226：不复制源章 `'3'`，统一盖当前章——版本章只由迁移模块写（补充规则 ⑦）；
/// * 232：源里没有这个下标，保持 [base] 的默认值（`'[]'` = 自定源安装顺序）。
List<String> _buildV3UpgradedSettings({
  required List<String> raw,
  required List<String> base,
}) {
  final upgraded = List<String>.of(base);
  while (upgraded.length < kSettingsSlotCount) {
    upgraded.add('');
  }
  for (var i = 0; i < kSettingsLayoutV3SlotCount && i < raw.length; i++) {
    // 跳过版本槽：它必须由本模块盖章，不能从旧盘继承。
    if (i == kSettingsLayoutVersionSlot) continue;
    upgraded[i] = raw[i];
  }
  upgraded[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return upgraded;
}

/// 磁盘 settings 内容 → 字符串数组；结构不合法时给出阻断码与原因。
///
/// 这里刻意**拒绝** `toString()` 猜值（与既有 `readSettings` 的宽松读法不同）：
/// 布局判读要求元素真实类型可证，猜出来的值会写进新布局（计划 §6.2 S1）。
_ParsedSettings _parseDiskSettings(String content) {
  Object? decoded;
  try {
    decoded = jsonDecode(content);
  } catch (error) {
    return _ParsedSettings.blocked(
      SettingsLayoutBlockCode.diskJsonMalformed,
      '磁盘 settings JSON 解析失败：$error；阻断留证、不回退镜像'
      '（计划 §6.2 S1）',
    );
  }
  if (decoded is! List) {
    return _ParsedSettings.blocked(
      SettingsLayoutBlockCode.diskTopLevelNotList,
      '磁盘 settings 顶层不是数组（实际 ${decoded.runtimeType}）；阻断留证'
      '（计划 §6.2）',
    );
  }
  final values = <String>[];
  for (var i = 0; i < decoded.length; i++) {
    final item = decoded[i];
    if (item is! String) {
      return _ParsedSettings.blocked(
        SettingsLayoutBlockCode.diskElementNotString,
        '磁盘 settings 第 $i 项不是字符串（实际 ${item.runtimeType}）；拒绝 toString '
        '猜值，阻断留证（计划 §6.2 S1）',
      );
    }
    values.add(item);
  }
  return _ParsedSettings.values(values);
}

class _ParsedSettings {
  const _ParsedSettings.values(this.values)
      : blockCode = null,
        reason = null;

  const _ParsedSettings.blocked(this.blockCode, this.reason) : values = null;

  final List<String>? values;
  final SettingsLayoutBlockCode? blockCode;
  final String? reason;
}

Future<_MirrorRead> _readPrefsMirror(SharedPreferences prefs) async {
  try {
    final mirror = prefs.getStringList(_kSettingsPrefsMirrorKey);
    // 返回副本：镜像内容不能与 SharedPreferences 内部缓存共享可变引用。
    return _MirrorRead.values(mirror == null ? null : List<String>.of(mirror));
  } catch (error) {
    return _MirrorRead.blocked(
      SettingsLayoutBlockCode.mirrorReadFailed,
      '读取 prefs 镜像 "$_kSettingsPrefsMirrorKey" 失败：$error；无法判断磁盘缺失时'
      '是否全新安装，阻断留证（计划 §6.2 ①）',
    );
  }
}

class _MirrorRead {
  const _MirrorRead.values(this.values)
      : blockCode = null,
        reason = null;

  const _MirrorRead.blocked(this.blockCode, this.reason) : values = null;

  final List<String>? values;
  final SettingsLayoutBlockCode? blockCode;
  final String? reason;
}

// ── 备份 / 原子写 / 镜像 ───────────────────────────────────────────────────

/// 真迁移前的备份（计划 §6.8）。调用方**只有**在确认需要布局语义转换
/// （旧布局 `rawLen ≤ 186`、`'a1'`、`'1'`、`'2'`、`'3'` 旧当前盘）时才调用它：
///
/// * **为什么只有真迁移才写备份**：全新安装没有「旧数据」可备份；镜像为源
///   恢复当前布局磁盘权威不做映射，拿默认数组/镜像当旧数据证据会污染恢复
///   现场。只有「旧布局 / 186 / `'a1'` / `'1'` / `'2'` / `'3'` → 当前布局」的
///   映射会不可逆地改变槽位语义，必须有备份。镜像为源的**真迁移**同样写备份
///   ——此时镜像就是用户数据的唯一副本，正是最需要恢复证据的场景。
/// * **为什么 `.tmp → flush → rename`**：备份也必须原子出现。直接写目标文件，
///   写到一半崩溃会留下半截 JSON——真出事故时它既不能恢复、又看起来像备份，
///   比没有备份更危险。flush 确保 rename 前内容已交给 OS，rename 同目录才
///   近似原子。
/// * **为什么写完还要读回校验**：磁盘可能静默截断 / 内容损坏（空间不足、
///   文件系统异常），只相信 write 成功是不够的；读回后要求 jsonDecode 成功且
///   **与源逐项一致**（这天然覆盖 §6.8 的「长度 == 源 rawLen、源为 227/231/232 时
///   226 == 源章、源 <227 时不含 226」三条）。
/// * **同名备份为什么一律不覆盖**：备份是首次迁移的现场证据。重试时若覆盖成
///   当前源，第一次损坏的那份数据就永久消失；所以只接受「内容与本次源一致」，
///   不一致就阻断留证，把判断交给人工。
/// * **备份失败为什么必须阻断而不是继续**：没有可回退证据的自动迁移等于
///   把用户设置一次性押上；计划要求「宁可卡住也不猜」。
///
/// 返回的阻断结果只表示失败，不代表备份不存在；调用方在阻断时**不得**删除
/// 可能已写好的 `.bak` / `.tmp`。
Future<_BackupOutcome> _ensurePreMigrationBackup({
  required SettingsCommitFileOps fileOps,
  required String backupPath,
  required List<String> source,
}) async {
  bool exists;
  try {
    exists = await fileOps.exists(backupPath);
  } catch (error) {
    return _BackupOutcome.blocked(
      SettingsLayoutBlockCode.backupVerifyFailed,
      '无法确认同名迁移备份是否存在：$error；阻断，不迁移（计划 §6.8）：'
      '$backupPath',
    );
  }

  if (exists) {
    // 保留首次证据：同名备份一律不覆盖，但内容必须与本次源一致，否则阻断。
    try {
      final existing = await fileOps.readString(backupPath);
      if (!_decodedSettingsMatchesSource(existing, source)) {
        return _BackupOutcome.blocked(
          SettingsLayoutBlockCode.backupConflict,
          '同名迁移备份已存在但与本次迁移源不一致；不覆盖首次证据、阻断留证'
          '（计划 §6.8）：$backupPath',
        );
      }
    } catch (error) {
      return _BackupOutcome.blocked(
        SettingsLayoutBlockCode.backupVerifyFailed,
        '已有同名迁移备份读取失败，无法校验一致性：$error；阻断，不迁移'
        '（计划 §6.8）：$backupPath',
      );
    }
    return _BackupOutcome.ok(backupPath);
  }

  final tmpPath = '$backupPath.tmp';
  try {
    await fileOps.writeString(tmpPath, jsonEncode(source));
    await fileOps.replaceFile(from: tmpPath, to: backupPath);
  } catch (error) {
    return _BackupOutcome.blocked(
      SettingsLayoutBlockCode.backupWriteFailed,
      '迁移备份写入失败：$error；阻断，不迁移（计划 §6.8）：$backupPath',
    );
  }

  // 读回校验（计划 §6.8：可 jsonDecode、长度 == 源 rawLen、源 227/231 时 226 ==
  // 源章、源 <227 时不含 226）。这里用「与源逐项一致」作为更强的等价校验：
  // 备份本就应逐项等于迁移前数组，任何长度/章节偏差都会在这里暴露。
  String? readBack;
  try {
    readBack = await fileOps.readString(backupPath);
  } catch (error) {
    return _BackupOutcome.blocked(
      SettingsLayoutBlockCode.backupVerifyFailed,
      '迁移备份读回失败，无法确认备份完整：$error；阻断，不迁移'
      '（计划 §6.8）：$backupPath',
    );
  }
  if (!_decodedSettingsMatchesSource(readBack, source)) {
    return _BackupOutcome.blocked(
      SettingsLayoutBlockCode.backupVerifyFailed,
      '迁移备份读回校验失败（内容 / 长度与迁移前数组不一致）；阻断，不迁移'
      '（计划 §6.8）：$backupPath',
    );
  }
  return _BackupOutcome.ok(backupPath);
}

class _BackupOutcome {
  const _BackupOutcome.ok(this.path)
      : blockCode = null,
        reason = null;

  const _BackupOutcome.blocked(this.blockCode, this.reason) : path = null;

  final String? path;
  final SettingsLayoutBlockCode? blockCode;
  final String? reason;
}

/// 备份内容是否与迁移源逐项一致（可解码 + 顶层 List + 全 String + 全等）。
bool _decodedSettingsMatchesSource(String? content, List<String> source) {
  if (content == null) return false;
  Object? decoded;
  try {
    decoded = jsonDecode(content);
  } catch (_) {
    return false;
  }
  if (decoded is! List || decoded.length != source.length) return false;
  for (var i = 0; i < source.length; i++) {
    final item = decoded[i];
    if (item is! String || item != source[i]) return false;
  }
  return true;
}

/// 原子写设置文件：同目录 `settings.tmp` → flush → rename 覆盖。
///
/// **为什么必须单次写（数组 + 226 版本章在同一个文件里）**：如果拆成「先写
/// 233 项数组、再单独写版本章」两步，两次写之间崩溃就会留下「233 项 + 空章」
/// ——下次启动命中判读表的阻断态（表第 7 行），用户会卡在冷读失败，且盘上
/// 既有旧布局的残留、又有新布局的形状，人工也难判断该按哪套恢复。单次
/// tmp+flush+rename 保证任何时刻磁盘上要么是完整旧布局、要么是完整新布局。
///
/// 与协调器 `_writeSettingsAtomic` 同一语义（同一份 [SettingsCommitFileOps]、
/// 同样的 `settings.tmp` 命名），因此迁移写盘与随后的普通提交不会出现两套
/// 写盘规则，也不会互相覆盖对方的 tmp。
Future<void> _writeSettingsAtomically(
  SettingsCommitFileOps fileOps, {
  required String dataPath,
  required String settingsPath,
  required List<String> values,
}) async {
  await fileOps.ensureDirectory(dataPath);
  final tmpPath = '$settingsPath.tmp';
  await fileOps.writeString(tmpPath, jsonEncode(values));
  await fileOps.replaceFile(from: tmpPath, to: settingsPath);
}

/// 重写 prefs 镜像；失败只返回 false 并记警告，由调用方决定是否继续。
Future<bool> _rewritePrefsMirror(
  SharedPreferences prefs,
  List<String> values,
) async {
  try {
    final written = await prefs.setStringList(_kSettingsPrefsMirrorKey, values);
    if (written) return true;
    LogManager.addLog(
      LogLevel.warning,
      'SettingsLayoutMigration',
      '磁盘已是迁移后布局，但 prefs 镜像写入返回 false；镜像将在下次设置提交时补齐',
    );
    return false;
  } catch (error) {
    LogManager.addLog(
      LogLevel.warning,
      'SettingsLayoutMigration',
      '磁盘已是迁移后布局，但 prefs 镜像写入失败：$error；镜像将在下次设置提交时补齐',
    );
    return false;
  }
}

// ── 杂项 ───────────────────────────────────────────────────────────────────

String? _resolveDataPath(String? dataPathOverride) {
  if (dataPathOverride != null) {
    final trimmed = dataPathOverride.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  try {
    final path = App.dataPath.trim();
    return path.isEmpty ? null : path;
  } catch (_) {
    // `App.dataPath` 是 `late final`：App.init 之前访问会抛 LateInitializationError。
    // 计划步骤 1.3：拿不到路径 → 阻断并留日志，不猜。
    return null;
  }
}

String _sourceLabel(SettingsLayoutSource source) =>
    source == SettingsLayoutSource.prefsMirror ? 'prefs 镜像' : '磁盘 settings ';

/// 构造一个**阻断**结果（计划 §6.2 补充规则 ⑥ 的完整语义）。
///
/// 阻断意味着调用方必须当这次布局准备失败处理，本模块在此之后不会再做任何
/// 写操作，也**保证此前没有发生下列任何一项**：
/// * 不写盘（settings 文件字节/mtime 不变）；
/// * 不盖章（226 保持原值）；
/// * 不迁移（映射只在内存里构建、且构建后未写盘）；
/// * 不删 pending（`settings_commit/pending.json` 归协调器，本模块从不触碰）；
/// * 不覆盖备份、不改名留证（原文件与可能已存在的 `.bak` 都保持原样）。
///
/// **原文件必须保留**：它是唯一能人工判读「用户到底处在哪套布局」的现场；
/// 改名/删除会让下次启动无从判读（甚至把损坏文件当空盘而走全新安装），
/// 也会破坏后续人工恢复的证据链。
///
/// 日志用 error 级别输出完整原因（含计划条目引用），接线方还会把
/// [SettingsLayoutPreparation.toCommitException] 交给协调器永久阻断。
SettingsLayoutPreparation _blocked({
  required SettingsLayoutBlockCode code,
  required String reason,
  required List<String> liveSettings,
  SettingsLayoutSource source = SettingsLayoutSource.none,
  int? sourceRawLength,
  String? sourceLayoutVersion,
  String? backupPath,
}) {
  LogManager.addLog(LogLevel.error, 'SettingsLayoutMigration', reason);
  return SettingsLayoutPreparation(
    settings: List<String>.of(liveSettings),
    source: source,
    sourceRawLength: sourceRawLength,
    sourceLayoutVersion: sourceLayoutVersion,
    migrated: false,
    diskWritten: false,
    prefsMirrorUpdated: false,
    backupPath: backupPath,
    blockCode: code,
    blockReason: reason,
  );
}
