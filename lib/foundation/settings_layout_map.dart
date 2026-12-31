/// 设置槽位布局的**唯一真相**：槽数 / 版本槽 / 旧→新真映射 / 反向表 /
/// 14 段区划 / 33 个预留槽登记 / 226 之后的扩展段（18 计划：旧布局 185 → 新布局
/// 227；57 计划：227 → **231**，新增扩展段 227..230「操作队列通知」；101 计划：
/// 231 → **232**，扩展段追加 231「源仓库地址」，版本章 `'2'` → `'3'`；108 计划：
/// 232 → **233**，扩展段追加 232「自定源显示顺序」，版本章 `'3'` → `'4'`）。
///
/// ## 阶段归属（18 计划阶段二收尾 + 57 / 101 / 108 计划扩展，重要）
///
/// * [kOldToNewSettingsSlot] 是设计稿 §3 的 90 条**真映射**；
///   [kNewToOldSettingsSlot]、[kSettingsLayoutSegments]、
///   [kSettingsLayoutReservedRanges] 同批落码。**57 / 101 / 108 计划不改这四张表**：
///   90 条映射与 14 段覆盖范围（95..225）一项未动；
/// * 2026-12-09 按**实际占用**把 132 / 133 / 222 / 223 / 224 / 225 六个槽从预留
///   转正；2026-12-11 再把 **138**（本地收藏「源打开优先度」）转正；2026-12-14
///   再把 **192**（112 计划：AI 工具与思考折叠显示）转正；2026-12-27 再把
///   **193 / 194**（127 计划：AI 接入 JS 自定源的能力开关与已选源列表）转正（见
///   [kSettingsLayoutSegments] 的段表算术）：14 段内变成 **98 活 +
///   33 预留 = 131**，段长与覆盖区间都不变，因此**不需要**在 226 之后追加补偿槽；
/// * `lib/base.dart` 的默认数组按同一张表搬值，并在版本槽 226 之后**追加扩展槽**
///   （57 计划 227..230，101 计划再追加 231，108 计划再追加 232），总长 **233**；
/// * [kCurrentSettingsLayoutVersion] = **`'4'`**（[kSettingsLayoutVersionV4]）：
///   本版本产出的盘 = 233 项 + 已重排值 + `'4'`；
/// * `'3'`（[kSettingsLayoutVersionV3]）是 101 计划产出的 232 项布局、
///   `'2'`（[kSettingsLayoutVersionV2]）是 57 计划产出的 231 项布局、
///   `'1'`（[kSettingsLayoutVersionV1]）是 18 计划产出的**旧最终布局**（227 项），
///   都必须由迁移模块识别并升级；
/// * 阶段一过渡章 `'a1'`（[kSettingsLayoutVersionIdentity]）只作为**历史章保留**，
///   供迁移模块识别阶段一产物并执行「真映射重排 + 盖当前章」的唯一升级路径
///   （18 计划 §6.2 补充规则 ④）。
///
/// ## 槽位结构（233 项）
///
/// 前缀 0..94（冻结，95 项）+ 重排区 95..225（131 项）+ 版本槽 226（1 项）+
/// 扩展段 227..232（6 项）= 233。**版本槽固定 226、不随扩展后移**（57 计划拍板）；
/// 因此「越界」一律按 `>= kSettingsSlotCount` 判断，并单独排除 226 这个版本槽。
///
/// ## 来源（改表前必须对照）
///
/// `.tmp-research/slots-03-分区方案.md`：
/// * §3「完整映射表」→ [kOldToNewSettingsSlot]（旧索引升序，90 行）；
/// * §3.1「反向对照」→ [kNewToOldSettingsSlot]；
/// * §2「新区划总表」→ [kSettingsLayoutSegments]；
/// * §5「预留槽登记表」→ [kSettingsLayoutReservedRanges]。
/// 扩展段（227..232）的来源是 `docs/计划/round-01/56-调研-操作通知设置项取号与落点.md`
/// §9.2/§9.3 与 `57-计划-操作队列通知设置项.md` §7 A1（227..230）；231 见
/// `101-计划-漫画源页源仓库列表与检查更新.md`；232 见
/// `108-计划-自定源排序.md`。
/// 默认值（各槽具体取值）的唯一权威是 `lib/base.dart`，本文件不重复登记默认值。
///
/// ## 维护规则（057 R12，必须遵守）
///
/// * 重排区 95..225 内，新功能**只能**占用本模块段尾的预留槽（模块内从低索引向
///   高索引依次占用，保持尾部连续空位）；**不得跨模块插队**、**不得**私开新槽
///   （057 R6/R7/R8 的单模块取号规则受 R12 布局变更流程约束）；
/// * **版本槽固定 226，扩展区 227..232 追加在其后；未来扩展继续向后追加**。
///   新增扩展槽必须走一次布局版本变更（版本章递增）、在
///   [kSettingsLayoutExtensionSegments] 登记，并同步 `kSettingsSlotCount`；
///   扩展段不参与 14 段 95..225 的算术；
/// * 预留耗尽 → 按 057 R12 重新走一次布局变更（整段扩容、版本章递增
///   `'2'`/`'3'`/`'4'`…），或优先把多项合并进一个版本化 JSON 槽，不得私开新槽；
/// * 占用预留前，先在 057 登记表登记「索引 / 键名 / 默认值 / 类型 / 归属计划 /
///   状态」（R7/R1/R9），再改代码；未登记的占用视为违规；
/// * 任何槽位增删都必须同步本文件的表、`lib/base.dart` 默认数组与
///   `test/settings_layout_map_test.dart`（正反表互逆 + 段表算术会拦下漏改）；
/// * 前缀 0..94 是冻结区：索引、语义、默认值一律不动，也不经过映射表；
/// * 「某个旧布局/迁移动视图的包是否包含某新槽」**只能**用
///   [settingsPackageCoversNewSlot]（原始长度 + 索引查表），反向查旧索引只能走
///   [oldIndexOfNewSettingSlot]；不得在导入/journal/迁移里另写长度比较或第二份
///   反向逻辑（审查 M3）。
library;

/// 设置槽位总数（18 计划：185 → 227；57 计划：227 → 231；101 计划：231 → 232；
/// 108 计划：232 → 233）。
///
/// 布局 = 前缀 0..94（冻结，95 项）+ 重排区 95..225（131 项）+ 版本槽 226
/// （1 项）+ 扩展段 227..232（6 项）= 233。版本槽固定 226，扩展槽追加在其后；
/// 再要新增槽位须按 057 R12 重新走一次布局变更（版本章递增）。
const int kSettingsSlotCount = 233;

/// 18 计划产出的**旧最终布局**长度（227 项，值已在新索引、版本章 `'1'`）。
///
/// 57 计划把总长扩到 231、101 计划再扩到 232、108 计划再扩到 233 后，现网用户盘
/// 仍可能是「227 项 + `'1'`」。迁移模块必须把它识别为
/// [SettingsPackageLayout.previousFinalLayout] 并升级为 233 + `'4'`，
/// **不能当未知长度阻断**（否则所有老用户无法启动）。导入侧也
/// 用它区分「旧最终 227 包」（6 个扩展槽保本机）与「新 233 包」（6 槽可覆盖）。
const int kSettingsLayoutPreviousSlotCount = 227;

/// 57 计划产出的布局长度（231 项，版本章 `'2'`）。
///
/// 101 计划把总长扩到 232（版本槽 226 之后追加源仓库地址槽 231）、108 计划再扩到
/// 233（追加自定源显示顺序槽 232）后，现网用户盘仍是「231 项 + `'2'`」。迁移模块
/// 必须把它识别为 231+`'2'` 并升级为 233 + `'4'`，**不能当未知长度阻断**——否则
/// 全部现网用户都无法启动（57 计划 §9 风险 2 的同型问题）。
///
/// 与 [kSettingsLayoutPreviousSlotCount] 的差别：231 是 57 计划那一轮的当前布局，
/// 0..230 的值已在新索引位置且包含操作队列通知四槽，升级时只需补 231/232 与换章，
/// **不需要任何重排**。
const int kSettingsLayoutV2SlotCount = 231;

/// 101 计划产出的布局长度（232 项，版本章 `'3'`）。
///
/// 108 计划把总长扩到 233（版本槽 226 之后追加自定源显示顺序槽 232）后，现网用户
/// 盘仍是「232 项 + `'3'`」。迁移模块必须把它识别为 232+`'3'` 并升级为
/// 233 + `'4'`，**不能当未知长度阻断**——这是本次布局变更的主路径（当前所有用户
/// 的盘都是它）。升级只需复制 0..231、补 232 默认值与换章，**不需要重排**。
const int kSettingsLayoutV3SlotCount = 232;

/// layoutVersion 槽位索引（**固定 226，不随扩展后移**）。
///
/// 57 计划起布局 = 版本槽 226 + 扩展段 227..232，因此本槽不再是数组最后一位。
/// 所有「越界」判断必须用 `>= kSettingsSlotCount`（233）并**单独排除**本槽；
/// 用 `>= kSettingsLayoutVersionSlot` 会把扩展槽误判成越界（57 计划 §9 风险 1）。
///
/// **只有布局迁移模块可以写这个槽**：`readSettings` / `updateSettings` /
/// `readDataFromJson` / 导入导出 / 任何归一化与补齐一律不得写它（计划 §6.1 步骤
/// 1.3 与 §6.2 补充规则 ⑦）。默认值 `''` 表示「未盖章」，不是任何合法版本。
const int kSettingsLayoutVersionSlot = 226;

/// 旧最终布局版本章（18 计划产出，227 项；**本版必须升级**）。
///
/// 磁盘数组为 227 项且版本槽 == `'1'` 时，表示已按 90 条真映射完成重排，但还
/// 缺少全部扩展槽（227..232）且版本章未升级。57 / 101 / 108 计划起它不再是当前
/// 布局，迁移模块必须识别并升级为 233 + `'4'`（[kCurrentSettingsLayoutVersion]）。
const String kSettingsLayoutVersionV1 = '1';

/// 57 计划的布局版本章（`'2'`；231 项，**历史章**）。
///
/// 磁盘数组为 231 项且版本槽 == `'2'` 时表示「已按 90 条真映射完成重排、已含
/// 操作队列通知四槽，但还没有源仓库地址槽（231）与自定源顺序槽（232）」。
/// 101 计划把布局扩到 232、108 计划再扩到 233 后，迁移模块必须识别它并升级为
/// 233 + `'4'`（[kCurrentSettingsLayoutVersion]）。
const String kSettingsLayoutVersionV2 = '2';

/// 101 计划的布局版本章（`'3'`；232 项，**历史章**）。
///
/// 磁盘数组为 232 项且版本槽 == `'3'` 时表示「含源仓库地址槽 231，但还没有
/// 108 计划追加的自定源顺序槽 232」。本版仍要把它升级为 233 + `'4'`
/// （[kSettingsLayoutVersionV4]）；这是本次布局变更的主要升级路径（现网用户盘）。
const String kSettingsLayoutVersionV3 = '3';

/// 当前布局版本章（108 计划起 = `'4'`；233 项）。
///
/// 磁盘数组为 [kSettingsSlotCount]（233）项且版本槽 == `'4'` 时才是当前布局。
/// 版本章与长度必须成对判读：233 + `'1'`/`'2'`/`'3'`/`'a1'`/`''` 等组合一律非法。
const String kSettingsLayoutVersionV4 = '4';

/// 阶段一过渡章（**历史章，本版本不再产出**）：磁盘 227 项、但值仍在旧索引位置。
///
/// 保留它只为让迁移模块**识别阶段一产物**并升级：读到 `227 + 'a1'` 时必须按
/// [kOldToNewSettingsSlot] 真映射重排、盖 [kCurrentSettingsLayoutVersion] 并写
/// 备份（18 计划 §6.2 表 `'a1'` 行 / 补充规则 ④）。
/// 若把 `'a1'` 当成「已是当前布局」跳过，90 个旧值就会留在旧索引被新常量静默
/// 错读——这正是阶段一必须用过渡章而不是直接盖 `'1'` 的原因（审查 M1）。
/// **最终盘不得停留在该章**。
const String kSettingsLayoutVersionIdentity = 'a1';

/// 冻结前缀长度（0..94 共 95 项）。
///
/// 前缀的索引、语义、默认值一律不动，也不经过映射表；旧备份导入只覆盖这一段
/// （外加显式白名单高号槽）。迁移、导入、journal 都必须引用本常量，禁止再写
/// 第二份字面量 `95`（计划 §6.3 步骤 2.4 的常量统一）。
const int kSettingsLayoutPrefixLength = 95;

/// 旧布局原始长度上限（旧索引 0..184 共 185 项；`rawLen ≤ 185` 都是历史旧盘）。
const int kSettingsLegacyLayoutLength = 185;

/// 旧布局 + 引导完成标记的原始长度（186 盘 = 185 项旧布局 + 旧索引 185 的标记）。
const int kSettingsLegacyWithGuideMarkerLength = 186;

/// 186 盘引导完成标记的**新布局**落点（其他/系统段预留位 223）。
///
/// 新布局 185 是 AI 槽（旧 141 `aiIndexUserOnly` 经真映射搬入），引导完成标记
/// 不得占 185；计划 §6.5 的硬决定是落到 223。迁移模块把 186 盘的 `raw[185]`
/// （任意值，含 `''`）搬到这里；导入侧不读也不写它（白名单只有 3 个高号槽）。
const int kSettingsGuideCompletionSlot = 223;

/// 当前构建使用的布局版本章（阶段切换的唯一开关，迁移模块的盖章与判读只认它）。
///
/// **当前 = [kSettingsLayoutVersionV4]（`'4'`）**：108 计划把布局从 232 扩到 233
/// （版本槽 226 之后追加自定源显示顺序槽 232），90 条真映射与 14 段维持不变。本版本
/// 产出的盘就是「233 项 + 已重排值 + 扩展槽默认值 + `'4'`」。
///
/// 历史章：
/// * [kSettingsLayoutVersionV3]（`'3'`）= 101 计划的 232 项布局（含源仓库地址槽
///   231），**必须升级**为 233 + `'4'`；
/// * [kSettingsLayoutVersionV2]（`'2'`）= 57 计划的 231 项布局（含操作队列通知
///   四槽 227..230），**必须升级**为 233 + `'4'`；
/// * [kSettingsLayoutVersionV1]（`'1'`）= 18 计划的旧最终布局（227 项），**必须
///   升级**为 233 + `'4'`（长度 [kSettingsLayoutPreviousSlotCount]，不是未知布局）；
/// * [kSettingsLayoutVersionIdentity]（`'a1'`）是阶段一恒等过渡章；阶段一的默认
///   数组是「旧值原位」布局，若当时直接盖 `'1'`，阶段二的判读会把「227 + `'1'`」
///   当成最终布局跳过重排 → 90 个旧值留在旧索引被新常量静默错读（审查 M1）。
///   过渡章让「恒等布局」与「最终布局」在盘上可区分，本版仍要把它升级到 `'4'`。
///
/// 版本章与数组长度必须**成对判读**：233 只认 `'4'`；232 只认 `'3'`（101 计划
/// 布局）；231 只认 `'2'`（57 计划布局）；227 认 `'1'`（旧最终）与 `'a1'`（过渡）；
/// 其余长度 + 章节组合一律阻断留证。
const String kCurrentSettingsLayoutVersion = kSettingsLayoutVersionV4;

/// 旧索引 → 新索引（设计稿 §3 的 90 条**真映射**，旧索引升序排列）。
///
/// * 下标 = 旧索引 - 95；表长必须正好 90（覆盖旧重排区 95..184 且无缺号）；
/// * 值 = 新索引，全部落在 95..222；90 个值互不重复，且不占用版本槽 226；
/// * 前缀 0..94 **冻结**，不经过本表（表内不得出现 <95 的值）；新增预留区
///   同样不经过本表（它们没有旧索引，值恒为 `''`）；
/// * 旧 167 / 177 两个空占位也在这 90 行里：分别映射到新 222 / 109（空占位转
///   模块预留），值仍是 `''`——因此「90 行覆盖」与「88 个在用槽」并不矛盾：
///   90 = 88 在用 + 2 空占位；
/// * 维护规则见文件头；改动必须与 [kNewToOldSettingsSlot] 严格互逆，否则
///   `test/settings_layout_map_test.dart` 会失败。
///
/// 逐行来源：设计稿 §3（旧索引升序 → 新索引）。**禁止凭记忆手推**；每行 10 项
/// 按旧索引升序排列，行末注释标出该行对应的旧索引范围。
const List<int> kOldToNewSettingsSlot = <int>[
  95, 96, 210, 211, 212, 213, 97, 98, 99, 100, // 旧 95..104
  101, 219, 220, 112, 113, 114, 115, 135, 136, 125, // 旧 105..114
  126, 127, 214, 102, 207, 160, 161, 162, 163, 164, // 旧 115..124
  165, 166, 173, 174, 175, 176, 177, 180, 167, 168, // 旧 125..134
  169, 181, 182, 184, 170, 215, 185, 186, 178, 179, // 旧 135..144
  171, 187, 188, 189, 190, 208, 103, 146, 147, 148, // 旧 145..154
  118, 119, 120, 121, 128, 129, 149, 150, 122, 151, // 旧 155..164
  130, 152, 222, 153, 154, 155, 221, 108, 137, 191, // 旧 165..174
  143, 172, 109, 140, 131, 183, 200, 201, 202, 203, // 旧 175..184
];

/// 新索引 → 旧索引（设计稿 §3.1 的反向对照，按新索引组织）。
///
/// 用途：由新槽反查「它承载的旧值来自哪里」，供后续迁移 / 导入覆盖判据使用
/// （计划 §6.3 步骤 2.1 的 `oldIndexOfNewSettingSlot` 只允许以本表为唯一来源，
/// 不得在别处写第二份反向逻辑）。
///
/// 键 = 新索引，值 = 旧索引；**键不存在**表示该新槽没有旧值来源：
/// * 前缀 0..94（冻结区，不经过映射表）；
/// * 33 个全新预留槽（如 104..107、195..199）与 10 个按实际占用转正、无旧值来源
///   的槽（132/133/222–225 于 2026-12-09 转正，138 于 2026-12-11 转正，
///   192 于 2026-12-14 转正，193/194 于 2026-12-27 转正）；
/// * 版本槽 226。
///
/// 特例：新 109 / 222 是旧 177 / 167 两个**空占位**的落点。为了与
/// [kOldToNewSettingsSlot] 严格互逆（测试逐项校验），本表保留 `109: 177`、
/// `222: 167`；但这两个新槽**都没有业务旧值**，不得按旧槽读取。
/// 222 于 2026-12-09 转正为「更新下载渠道」的在用槽（109 仍是预留），
/// 「包内是否覆盖该新槽」的判据见 [settingsPackageCoversNewSlot]。
///
/// 维护规则见文件头；本表必须与正向表一一对应，修改任一张都要同步另一张。
const Map<int, int> kNewToOldSettingsSlot = <int, int>{
  // 本地库与浏览（新 95..107，映射落点 9 个）
  95: 95, 96: 96, 97: 101, 98: 102, 99: 103,
  100: 104, 101: 105, 102: 118, 103: 151,
  // 下载与迁移（新 108..111，映射落点 2 个；109 = 旧 177 空占位转预留）
  108: 172, 109: 177,
  // 压缩包（新 112..117）
  112: 108, 113: 109, 114: 110, 115: 111,
  // 图集与插画（新 118..124）
  118: 155, 119: 156, 120: 157, 121: 158, 122: 163,
  // 阅读器与图像（新 125..134；128/129/130 是阅读器图像派生组，连续）
  125: 114, 126: 115, 127: 116, 128: 159, 129: 160, 130: 165, 131: 179,
  // 收藏与查询（新 135..139）
  135: 112, 136: 113, 137: 173,
  // 历史与记录（新 140..142）
  140: 178,
  // 探索与搜索（新 143..145）
  143: 175,
  // Pixiv（新 146..159）
  146: 152, 147: 153, 148: 154, 149: 161, 150: 162,
  151: 164, 152: 166, 153: 168, 154: 169, 155: 170,
  // AI（新 160..199；180..183 是标签族，受保护三槽 = 180/182/183）
  160: 120, 161: 121, 162: 122, 163: 123, 164: 124,
  165: 125, 166: 126, 167: 133, 168: 134, 169: 135,
  170: 139, 171: 145, 172: 176, 173: 127, 174: 128,
  175: 129, 176: 130, 177: 131, 178: 143, 179: 144,
  180: 132, 181: 136, 182: 137, 183: 180, 184: 138,
  185: 141, 186: 142, 187: 146, 188: 147, 189: 148,
  190: 149, 191: 174,
  // 封面动效（新 200..206）
  200: 181, 201: 182, 202: 183, 203: 184,
  // 外观与卡片（新 207..209）
  207: 119, 208: 150,
  // 服务端与运行模式（新 210..218）
  210: 97, 211: 98, 212: 99, 213: 100, 214: 117, 215: 140,
  // 其他/系统（新 219..225；222 = 旧 167 空占位转预留）
  219: 106, 220: 107, 221: 171, 222: 167,
};

/// 新布局的一个模块段（设计稿 §2 区划总表）。
///
/// 段内「在用槽」连续排在段首、「预留槽」连续排在段尾；同一模块的现有槽全部
/// 落在同一段内。段表只描述**新布局**区划，不参与索引映射，用途是：
/// * 作为「新功能只能占本模块预留、不得插队」的维护依据；
/// * 作为 `test/settings_layout_map_test.dart` 的段算术校验输入。
///
/// 57 计划起的 226 扩展段（[kSettingsLayoutExtensionSegments]）复用同一类型，
/// 但它们不参与 14 段的 88/43/131 算术。
class SettingsLayoutSegment {
  const SettingsLayoutSegment({
    required this.name,
    required this.startSlot,
    required this.endSlot,
    required this.activeSlots,
    required this.reservedSlots,
  });

  /// 模块名（与设计稿 §2 的模块列、057 登记表的分组一致）。
  final String name;

  /// 段起始新索引（含）。
  final int startSlot;

  /// 段结束新索引（含）。
  final int endSlot;

  /// 本段在用槽数（已落语义的槽；14 段合计必须为 98，扩展段不计入）。
  ///
  /// 90 条真映射只覆盖其中 88 个槽（旧 167/177 的空占位落在预留槽上）；
  /// 132/133/222/223/224/225 这 6 个槽是 2026-12-09 按**实际占用**从预留转正的，
  /// 138 是 2026-12-11 按**实际占用**从预留转正的（本地收藏「源打开优先度」）；
  /// 192 是 2026-12-14 转正的（112 计划：AI 工具与思考折叠显示 `aiToolRunFold`）；
  /// 193/194 是 2026-12-27 转正的（127 计划：AI 接入 JS 自定源的能力开关与已选源
  /// 列表，见 `foundation/ai/ai_settings.dart` / `ai_js_sources.dart`）；
  /// 它们没有旧索引来源，也不出现在 [kOldToNewSettingsSlot] 里。
  final int activeSlots;

  /// 本段可占用预留槽数（含原空占位转正；14 段合计必须为 33，扩展段不计入）。
  final int reservedSlots;

  /// 段长（= 结束 - 起始 + 1，必须等于 [activeSlots] + [reservedSlots]）。
  int get length => endSlot - startSlot + 1;

  /// 本段预留区起始索引（预留区连续排在段尾）。
  ///
  /// 无预留段（扩展段）该值为 `endSlot + 1`，例如 227..232 的扩展段得到 233
  /// ——只用于算术一致性断言，不代表 233 是存在的槽。
  int get reservedStartSlot => endSlot - reservedSlots + 1;

  /// 本段在用槽区结束索引（含）。预留区从它的下一位开始。
  int get activeEndSlot => reservedStartSlot - 1;
}

/// 14 个模块段（设计稿 §2，按新索引升序、首尾相接覆盖 95..225）。
///
/// 段表算术（测试逐项校验）：
/// * 活槽合计 **98** = 90 旧槽 - 167/177 两个空占位 + **10 个**按实际占用
///   转正的槽（132 JM 调度策略、133 阅读器图像管线、222–225 其他/系统、
///   138 本地收藏「源打开优先度」、192 AI 工具与思考折叠、193/194 AI 接入 JS
///   自定源）；旧 95/96 虽索引不变，仍属于本表第 1 段（95..107）的在用槽；
/// * 预留合计 **33** = 43 原有预留 - 上一条的 10 个转正槽（43 = 新增 41 +
///   原空占位转正 2：177→109、167→222）；
/// * 98 + 33 = 131 = 95..225 的槽数；版本槽 226 与扩展段 227..232 都不属于
///   本表（57 / 101 / 108 计划把 6 个扩展槽登记在
///   [kSettingsLayoutExtensionSegments]）。
///
/// ## 转正后「在用区连续」的排法（2026-12-09 / 12-11 / 12-14 / 12-27，别改回去）
///
/// 段表要求「在用槽从段首连续排满、预留紧跟其后贴段尾」，而本表**按槽的实际
/// 使用情况**登记，不描述占用的先后顺序。因此转正后：
/// * 阅读器与图像 125..134：125..133 在用 + 134 预留（132 = JM 重组调度策略、
///   133 = 阅读器图像管线策略新档，都是业务实际在用的槽，2026-12-09 转正）；
/// * 收藏与查询 135..139：135..138 在用 + 139 预留（138 = 本地收藏「源打开
///   优先度」，2026-12-11 转正，占用模块内从低索引起的第一个预留槽，尾部仍连续）；
/// * AI 160..199：160..194 在用 + 195..199 预留（192 = AI 工具与思考折叠显示
///   `aiToolRunFold`，112 计划 2026-12-14 转正；193/194 = AI 接入 JS 自定源的
///   能力开关 `aiCapabilityJsSource` 与已选源列表 `aiJsSourceKeys`，127 计划
///   2026-12-27 转正——段内从低索引起连续占用，尾部 5 格预留仍连续）；
/// * 其他/系统 219..225：**七格全部在用、零预留**。段内 222（更新下载渠道）、
///   223（引导完成标记）、224（漫画源「不再提示」）**本来就在用**，只是当时登记成
///   预留；若只把 224 标成在用、把 222/223 留在预留，会把段切成
///   「在用–预留–在用–预留」两段，破坏连续性与 [SettingsLayoutSegment] 的 getter
///   语义——所以按实际占用把 222–225 一并并入在用区。该段自此没有预留，
///   [SettingsLayoutReservedRange] 用空区间（start = endSlot + 1）表示。
///   222 的默认值仍是 `''`（空串 = 正式档，语义见 `update_channel.dart`）。
///
/// 第 1 段名称带括号说明（含权限/目录用法），是为了与设计稿 §2 / §5 的口径一致：
/// 旧 101/102/151 并入本地库模块，不单独成段。
const List<SettingsLayoutSegment> kSettingsLayoutSegments =
    <SettingsLayoutSegment>[
  SettingsLayoutSegment(
    name: '本地库与浏览（含权限/目录用法）',
    startSlot: 95,
    endSlot: 107,
    activeSlots: 9,
    reservedSlots: 4,
  ),
  SettingsLayoutSegment(
    name: '下载与迁移',
    startSlot: 108,
    endSlot: 111,
    activeSlots: 1,
    reservedSlots: 3,
  ),
  SettingsLayoutSegment(
    name: '压缩包',
    startSlot: 112,
    endSlot: 117,
    activeSlots: 4,
    reservedSlots: 2,
  ),
  SettingsLayoutSegment(
    name: '图集与插画',
    startSlot: 118,
    endSlot: 124,
    activeSlots: 5,
    reservedSlots: 2,
  ),
  SettingsLayoutSegment(
    name: '阅读器与图像',
    startSlot: 125,
    endSlot: 134,
    activeSlots: 9,
    reservedSlots: 1,
  ),
  SettingsLayoutSegment(
    name: '收藏与查询',
    startSlot: 135,
    endSlot: 139,
    activeSlots: 4,
    reservedSlots: 1,
  ),
  SettingsLayoutSegment(
    name: '历史与记录',
    startSlot: 140,
    endSlot: 142,
    activeSlots: 1,
    reservedSlots: 2,
  ),
  SettingsLayoutSegment(
    name: '探索与搜索',
    startSlot: 143,
    endSlot: 145,
    activeSlots: 1,
    reservedSlots: 2,
  ),
  SettingsLayoutSegment(
    name: 'Pixiv',
    startSlot: 146,
    endSlot: 159,
    activeSlots: 10,
    reservedSlots: 4,
  ),
  SettingsLayoutSegment(
    name: 'AI',
    startSlot: 160,
    endSlot: 199,
    activeSlots: 35,
    reservedSlots: 5,
  ),
  SettingsLayoutSegment(
    name: '封面动效',
    startSlot: 200,
    endSlot: 206,
    activeSlots: 4,
    reservedSlots: 3,
  ),
  SettingsLayoutSegment(
    name: '外观与卡片',
    startSlot: 207,
    endSlot: 209,
    activeSlots: 2,
    reservedSlots: 1,
  ),
  SettingsLayoutSegment(
    name: '服务端与运行模式',
    startSlot: 210,
    endSlot: 218,
    activeSlots: 6,
    reservedSlots: 3,
  ),
  SettingsLayoutSegment(
    name: '其他/系统',
    startSlot: 219,
    endSlot: 225,
    activeSlots: 7,
    reservedSlots: 0,
  ),
];

/// **226 版本槽之后**的扩展段（不属于 14 段 95..225 的模块区划）。
///
/// 57 计划把布局从 227 扩到 231：版本槽固定 226，4 个「操作队列通知」槽追加为
/// 扩展段 227..230；101 计划（2026-12-11）再把布局扩到 232，在同一段尾追加
/// **231 源仓库地址**（`kSourceRepositoryUrlSettingIndex`，默认 `''` = 用 venera
/// 官方仓库）；108 计划（2026-12-11）再扩到 233，同段尾追加 **232 自定源显示顺序**
/// （`kCustomSourceOrderSettingIndex`，默认 `'[]'` = 安装顺序，见
/// `foundation/custom_source_order.dart`）。扩展段的语义与
/// [kSettingsLayoutSegments] 相同（段内活槽连续排在段首、预留连续排在段尾），
/// 但**不参与** 14 段的算术校验（14 段是 98 活 + 33 预留 = 131，覆盖 95..225），
/// 也不出现在 [kSettingsLayoutReservedRanges]（无预留槽）。
///
/// 为什么 231/232 都挂在本段而不是新开一段：原「其他/系统」段已经零预留，按
/// 057 R12 只能走布局变更；新开一段要求至少写清一段独立归属，而这三者同属
/// 设置页扩展、共享同一轮版本章变更。段名按最新占用方更新以免登记表名不副实
/// ——段名只用于文档与算术校验，不参与任何运行期判据。
///
/// 维护规则：新增扩展槽必须走一次布局版本变更（`kSettingsSlotCount` + 版本章递增）、
/// 在这里登记，并同步 `lib/base.dart` 默认数组；不得私开未登记槽位（057 R12）。
const List<SettingsLayoutSegment> kSettingsLayoutExtensionSegments =
    <SettingsLayoutSegment>[
  SettingsLayoutSegment(
    name: '操作队列通知、源仓库与自定源排序',
    startSlot: 227,
    endSlot: 232,
    activeSlots: 6,
    reservedSlots: 0,
  ),
];

/// 一个新布局模块段内的连续预留区（设计稿 §5 预留槽登记表）。
///
/// 共 **33** 槽 = 原有 43 槽（新增 41 + 原空占位转正 2：177→109、167→222）
/// 减去按实际占用转正的 10 个槽（2026-12-09：132、133、222、223、224、225；
/// 2026-12-11：138；2026-12-14：192 = 112 计划 AI 工具与思考折叠显示；
/// 2026-12-27：193、194 = 127 计划 AI 接入 JS 自定源的能力开关与已选源列表）；
/// 默认值一律 `''`（「其他/系统」已零预留，用空区间登记，
/// 见该条 ownerNote）。
/// 出现「默认非空却在预留区」只可能是**误登记**——业务上已用的槽必须同时
/// 从预留区移出、计入段表 [SettingsLayoutSegment.activeSlots]。
/// 这些槽是「已登记、允许占用」的空位，**不是**未登记的匿名空位（057 R7）。
/// 占用前必须先按 057 登记表登记，再改代码；未登记的占用视为违规。
class SettingsLayoutReservedRange {
  const SettingsLayoutReservedRange({
    required this.segmentName,
    required this.startSlot,
    required this.endSlot,
    required this.ownerNote,
  });

  /// 所属模块名（必须与 [kSettingsLayoutSegments] 中某个段的 [SettingsLayoutSegment.name] 一致）。
  final String segmentName;

  /// 预留区起始新索引（含）。
  ///
  /// 零预留段用 `endSlot + 1` 表示空区间（与 [SettingsLayoutSegment.reservedStartSlot]
  /// 一致），此时区间里没有任何槽。
  final int startSlot;

  /// 预留区结束新索引（含）。
  final int endSlot;

  /// 可占用方 / 预留理由（阶段二预留，owner 见 057 登记表）。
  final String ownerNote;

  /// 本预留区槽数（零预留的空区间得到 0）。
  int get slotCount => endSlot - startSlot + 1;
}

// 空区间读取约定：零预留段用 `startSlot = endSlot + 1`（如 226..225 → 0 槽）。
// [isSettingsLayoutReservedSlot] 的循环在 `slot <= endSlot` 处自然不成立，
// 因此不会把任何槽判成预留；测试 ⑤ 也按「start <= end 才展开」处理。

/// 14 段各自的连续预留区（设计稿 §5，合计 **33** 槽；2026-12-09 前为 43）。
///
/// 每段预留区都紧贴段尾、与段表 [SettingsLayoutSegment.reservedSlots] 对齐；
/// `test/settings_layout_map_test.dart` 会逐段校验「预留区范围 / 槽数 / 模块名」
/// 三者一致。**零预留的段**（2026-12-09 起是「其他/系统」）必须登记一条
/// `startSlot = endSlot + 1` 的空区间，保持「每段恰有一条预留登记」的结构。
/// 特殊 owner：
/// * 109 = 原 177：**仅限** 048「下载后自动刷新」计划，取消前不得被其他功能占用。
///
/// 三条不变式（测试 ⑤ 逐条守）：
/// 1. 预留槽默认值一律 `''`（不写 `''` 就说明它已是业务用的活槽，必须转正）；
/// 2. 预留区里只有 109 可以出现在 [kNewToOldSettingsSlot] 里——那是旧 177 空占位的
///    落点，为了让正反表严格互逆而保留，业务上仍是预留位（[isSettingsLayoutReservedSlot]
///    对它返回 `true`）；222（旧 167 落点）已于 2026-12-09 转正；
/// 3. 转正 = 同时改三处：从本表移出、`activeSlots`/`reservedSlots` 各加减 1、
///    在 `base.dart` 注释写明占用方。
const List<SettingsLayoutReservedRange> kSettingsLayoutReservedRanges =
    <SettingsLayoutReservedRange>[
  SettingsLayoutReservedRange(
    segmentName: '本地库与浏览（含权限/目录用法）',
    startSlot: 104,
    endSlot: 107,
    ownerNote: '本地库模块：来源视图新档位、浏览/权限模式、目录用法、合集识别策略；'
        '禁止 AI/Pixiv/下载等跨模块占用。阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '下载与迁移',
    startSlot: 109,
    endSlot: 111,
    ownerNote: '109 = 原 177 空占位转正：仅限 048 衍生「下载后自动刷新」计划，取消前'
        '不得被其他功能占用；110–111 = 下载引擎/目录迁移新功能（编码、重试、并发、'
        '迁移开关）。阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '压缩包',
    startSlot: 116,
    endSlot: 117,
    ownerNote: '压缩包模块：解压策略、阅读缓存、密码策略、新压缩格式支持。'
        '阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '图集与插画',
    startSlot: 123,
    endSlot: 124,
    ownerNote: '图集模块：新视图模式、瀑布流布局参数、卡片模板新字段。'
        '阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '阅读器与图像',
    startSlot: 134,
    endSlot: 134,
    ownerNote: '132 已转正（JM 图片重组调度策略 JSON，见 foundation/jm_recombine_schedule.dart）、'
        '133 已转正（阅读器图像管线策略新档，2026-12-09 均由业务实际占用）；'
        '134 = 阅读器模块剩余新档位（解码内存策略、并发/宽度类参数）；'
        '禁止占用 128–130（159/160/165 派生组）。阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '收藏与查询',
    startSlot: 139,
    endSlot: 139,
    ownerNote: '138 已转正（本地收藏「源打开优先度」，`sourceOpenPrioritySettingIndex`，'
        '2026-12-11 由业务实际占用）；139 = 收藏模块剩余新档位（来源视图新档位、'
        '查询字段顺序与过滤策略）。阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '历史与记录',
    startSlot: 141,
    endSlot: 142,
    ownerNote: '历史模块：打开方式新档位、记录保留/清理策略。'
        '阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '探索与搜索',
    startSlot: 144,
    endSlot: 145,
    ownerNote: '探索模块：缓存策略扩展、搜索默认项/排序记忆。'
        '阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: 'Pixiv',
    startSlot: 156,
    endSlot: 159,
    ownerNote: 'Pixiv 模块：下载命名、收藏策略、详情流、探索选择任一方向的扩展。'
        '阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: 'AI',
    startSlot: 195,
    endSlot: 199,
    ownerNote: 'AI 模块：新能力开关、服务商/模型参数、提示词族扩展、行为/显示项；'
        '禁止插入 180–183 标签族内部，新增受保护槽仍须两阶段协议并同步协调器常量。'
        '192 已于 2026-12-14 按实际占用转正（112 计划：AI 工具与思考折叠显示 '
        '`aiToolRunFold`，默认 `\'1\'` 且空串视同开）；193/194 已于 2026-12-27 按实际'
        '占用转正（127 计划：AI 接入 JS 自定源的能力开关 `aiCapabilityJsSource` 与'
        '已选源列表 `aiJsSourceKeys`），本段预留区自 195 起。'
        '阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '封面动效',
    startSlot: 204,
    endSlot: 206,
    ownerNote: '封面动效模块：列表/瀑布流动效新参数、新动效类型、弹簧手感档位。'
        '阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '外观与卡片',
    startSlot: 209,
    endSlot: 209,
    ownerNote: '外观模块：字号档位、卡片信息新字段。阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '服务端与运行模式',
    startSlot: 216,
    endSlot: 218,
    ownerNote: '服务端模块：运行模式档、发现方式、端口/地址类、服务端后台新开关。'
        '阶段二预留，owner 见 057 登记表',
  ),
  SettingsLayoutReservedRange(
    segmentName: '其他/系统',
    startSlot: 226,
    endSlot: 225,
    ownerNote: '本段 219–225 已无预留：219/220 外显工具、221 漫画源派生 JSON、'
        '222 更新下载渠道（默认 `""` = 正式）、223 引导完成标记 '
        '`kSettingsGuideCompletionSlot`、224 漫画源管理「不再提示」'
        '`confirmPreferenceIndex`、225 系统兜底（外显工具扩展位）——全部按实际占用'
        '转正（2026-12-09）。startSlot 用段尾 + 1 表示空区间，只用于算术、不是存在的槽；'
        '后续系统级新设置按 057 R12 走布局变更，owner 见 057 登记表',
  ),
];

// ── 覆盖判据 / 反向查询（迁移与备份导入共用的唯一真相） ─────────────────────
//
// 18 计划 §6.3 步骤 2.1/2.4：反向查旧索引、以及「包内到底有没有这一项」的判据
// 都必须以本文件的四张表为唯一来源。导入、journal 与后续任何兼容路径只允许
// 调用下面的函数，不得在别处写第二份反向逻辑或长度比较。

/// 新布局索引 [newIndex] 承载的**旧布局索引**；没有旧值来源返回 `null`。
///
/// * 前缀 0..94：恒等返回自身（冻结区不经过映射表）；
/// * 重排区：查 [kNewToOldSettingsSlot]；
/// * 预留槽：`null` —— 它们尚未绑定语义（如仍在预留区的 109 = 旧 177 空占位）；
///   反查表里的 109→177 / 222→167 只为与正向表严格互逆，**不得**当成旧值来源；
///   222 已转正，不再走这条短路（查表得到 167，同属「结构落点、非业务旧值」）；
/// * 版本槽 226：`null`（版本章不是设置值，也没有旧来源）；
/// * 扩展段 227..232：`null` —— 它们是 57 / 101 / 108 计划新增的槽，
///   `kNewToOldSettingsSlot` 里没有对应键（`Map<int, int>` 缺失键自动返回 null），
///   本函数只是提前判越界；
/// * 越界索引：`null`。
///
/// **越界上界是 [kSettingsSlotCount]（233）而不是版本槽 226**：版本槽固定在 226、
/// 扩展槽在其后，用 `>= kSettingsLayoutVersionSlot` 会把 227..232 误判成越界
/// （57 计划 §9 风险 1）。所以这里必须显式单独排除 226。
///
/// 计划 §6.3 步骤 2.1 要求本函数只允许以本表为唯一来源：导入覆盖判据
/// （[settingsPackageCoversNewSlot]）与后续 journal 旧家族映射都复用它。
int? oldIndexOfNewSettingSlot(int newIndex) {
  if (newIndex < 0 || newIndex >= kSettingsSlotCount) return null;
  if (newIndex == kSettingsLayoutVersionSlot) return null;
  if (newIndex < kSettingsLayoutPrefixLength) return newIndex;
  if (isSettingsLayoutReservedSlot(newIndex)) return null;
  return kNewToOldSettingsSlot[newIndex];
}

/// [newIndex] 是否落在 14 段的**预留区**（[kSettingsLayoutReservedRanges]）。
///
/// 预留槽默认值恒为 `''`、尚未绑定语义（唯一例外见下），这里**只按预留登记表
/// 判定**：业务上已经在用的槽必须同时从预留表移出（2026-12-09 的转正就是这么做的），
/// 否则「在用/预留」两个口径会自相矛盾。
///
/// ⚠️ 109 是唯一「默认空串、仍在预留区」的槽：旧 177 空占位的落点，也出现在
/// [kNewToOldSettingsSlot] 里（为了与正向表严格互逆），业务上仍是预留位。
/// 109 / 222 的「不随备份导入」保护要分两种情况：
/// * 109：预留区 → 本函数返回 `true` → [settingsPackageCoversNewSlot] 直接 false；
/// * 222（已于 2026-12-09 转正为「更新下载渠道」）：本函数返回 `false`，
///   `covers` 对新包判 true；它**不随备份导入**靠的是导入白名单
///   `kUserDataImportableHighSettings`（`user_data_transfer.dart`）不含 222。
///   若将来要把 222 加进白名单，必须先评估「备份改下载渠道」是否可接受。
bool isSettingsLayoutReservedSlot(int newIndex) {
  for (final range in kSettingsLayoutReservedRanges) {
    if (newIndex >= range.startSlot && newIndex <= range.endSlot) return true;
  }
  return false;
}

/// 导入包是否「真的包含」新布局索引 [newIndex] 这一项。
///
/// ## 判据只用「原始包长度 + 索引查表」
///
/// **为什么不能用 `mapped.length`**：旧包（95 / 177 / 179 / 181 / 185 等历史长度）
/// 生成新布局取值视图后一律被补成 [kSettingsSlotCount] 项，`mapped.length > newIndex`
/// 会恒真——白名单高号槽会被默认值覆盖本机、短包保护也会全部失效（审查 M3）。原始
/// 长度才保留「包里到底有没有这一项」的语义；取值走新布局视图 `mapped[newIndex]`。
/// **两者严格分开，任何「包内是否包含」的判断都不得看视图长度。**
///
/// ## 规则
/// * 前缀 0..94（冻结区）：任何布局都索引恒等 → `importedRawLen > newIndex`；
/// * 预留槽（[isSettingsLayoutReservedSlot]）与版本槽 226：`false`（没有可导入
///   语义，默认值恒为 `''`；其中最典型的是仍在预留区的 109）；
/// * 已转正但没有业务旧值的槽（132 / 133 / 222 / 223 / 224 / 225）：判据本身只
///   看「长度 + 索引」，当前新布局包会返回 `true`（227 旧最终包仅 222 因旧 167 在
///   包内而返回 `true`）。**它们不随备份导入靠的是导入白名单**
///   `kUserDataImportableHighSettings`（`user_data_transfer.dart`；2026-12-30 起
///   含 AI 160..194），而不是本判据；
/// * 旧布局（≤185 / 186 引导标记盘 / `isFinalNewLayout: false` 的 `'a1'` 过渡包
///   与 `227+'1'` 旧最终包）：[newIndex] 经反向表找旧索引；没有旧来源（新布局
///   新增槽、扩展槽 227..232，以及 2026-12-09 转正但无旧索引的 132/133/
///   223/224/225）→ `false`；否则 `importedRawLen > 旧索引`（例如新 108 对应旧
///   172，181 项包 → `181 > 172`）；
/// * 本轮之前的「值已在新索引」布局包（`232+'3'` 与 `231+'2'`）：包与当前布局
///   只差扩展段尾部的几个新槽，判据同样是 `importedRawLen > newIndex`（232 项包
///   覆盖 0..231、231 项包覆盖 0..230）；
/// * 当前新布局包（233 + `'4'`）：`importedRawLen > newIndex`。注意是 `>` 不是
///   `>=`：233 项包里 226 是版本槽、最后一个设置槽是 232。
///
/// [isFinalNewLayout] 省略时按长度推断（`importedRawLen >= kSettingsSlotCount`
/// 视为当前新布局）。**长度 227 的两种包（`'a1'` 过渡包与 `'1'` 旧最终包）值语义
/// 完全不同，调用方必须显式传 `false`**，否则扩展槽/预留槽会被误判成「包内已有」。
///
/// 旧包分支允许的长度只有 ≤186 与 227；187..230、>233 都不是任何已知历史布局能
/// 产生的长度（231 与 232 已由上面的「上一轮当前布局」分支识别；调用方应先拒绝
/// 其余未知长度包）；这里与其它无法证明的输入一样防御性返回 `false`，绝不猜覆盖
/// 关系。
///
/// ⚠️ 231 / 232 分别是 57 计划的 `'2'` 与 101 计划的 `'3'` 布局（值已在新索引），
/// 到达这里时 `isFinalNewLayout` 已为 false：它们走上面「上一轮当前布局」分支按
/// 长度判覆盖，**不得**退化成「只有前缀可导入」——否则用户的旧备份会静默丢设置。
bool settingsPackageCoversNewSlot(
  int newIndex,
  int importedRawLen, {
  bool? isFinalNewLayout,
}) {
  if (newIndex < 0 || newIndex >= kSettingsSlotCount) return false;
  if (newIndex == kSettingsLayoutVersionSlot) return false;
  if (newIndex < kSettingsLayoutPrefixLength) return importedRawLen > newIndex;
  if (isSettingsLayoutReservedSlot(newIndex)) return false;

  final finalNew = isFinalNewLayout ?? importedRawLen >= kSettingsSlotCount;
  if (finalNew) {
    return importedRawLen >= kSettingsSlotCount && importedRawLen > newIndex;
  }
  // 232+'3'（101 计划）与 231+'2'（57 计划）：值已落在当前索引位置，包与当前布局
  // 只差扩展段尾部新增的槽。按长度直接判「包内有没有这个下标」。
  if (importedRawLen == kSettingsLayoutV3SlotCount ||
      importedRawLen == kSettingsLayoutV2SlotCount) {
    return importedRawLen > newIndex;
  }
  // 旧布局 / 186 / `'a1'`（227）/ 旧最终 227：只认识 ≤186 与 227 两个长度。
  // 227 旧最终包没有扩展槽 227..232（oldIndex 为 null → false），因此扩展槽保持
  // 本机值；其余旧槽仍按旧索引表判覆盖。
  if (importedRawLen > kSettingsLegacyWithGuideMarkerLength &&
      importedRawLen != kSettingsLayoutPreviousSlotCount) {
    return false;
  }
  final oldIndex = oldIndexOfNewSettingSlot(newIndex);
  return oldIndex != null && importedRawLen > oldIndex;
}
