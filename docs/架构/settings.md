# 设置布局与导入导出（settings）

> 已核实范围：`lib/foundation/settings_layout_map.dart`、`lib/foundation/settings_layout_migration.dart`、`lib/foundation/user_data_transfer.dart`、`lib/foundation/source_repository.dart`、`lib/base.dart` 的默认数组与三处归一化、`lib/foundation/ai/ai_js_sources.dart`（193/194 读写与 127 基础层）、`lib/foundation/ai/ai_settings.dart`、`docs/计划/round-01/18-计划-设置槽位重排与兼容迁移.md`、`57-计划-操作队列通知设置项.md`、`59-审查-执行审查-操作队列通知设置项.md`、`101-计划-漫画源页源仓库列表与检查更新.md`、`109-计划-自定源显示顺序.md`、`112-计划-AI工具与思考折叠显示.md`、`127-计划-AI接入JS源搜索与下载.md`、`Z-plan/新需求-主线-第二十轮/057-计划-设置索引登记与取号治理.md` §5。**真机/构建验证未做**（见 `交接待办.md`）。

`settings` 是 `List<String>` 的**位置寻址**数组：索引即槽位，语义由布局表唯一决定。改槽位/加设置前先读本文与 057 登记表。

## 当前布局（2026-12-12 起：233 槽）

| 事实 | 值 | 证据 |
|---|---|---|
| 槽数 | `kSettingsSlotCount = 233`（0..232） | `settings_layout_map.dart` |
| 版本槽 | 226 `kSettingsLayoutVersionSlot`，**固定不移动**（58 号审查前的旧规则「版本槽永远是最后一位」已作废） | 同上 |
| 当前版本章 | `kCurrentSettingsLayoutVersion = '4'`；`'3'` = 101 计划 232 布局（必须升级）；`'2'` = 57 计划 231 布局（必须升级）；`'1'` = 18 计划旧最终布局（必须升级）；`'a1'` = 阶段一过渡 | 同上 |
| 前缀 | 0..94 冻结（95 项，不参与重排） | 同上 |
| 14 段重排区 | 95..225：**98 活 + 33 预留**（`kSettingsLayoutSegments` / `kSettingsLayoutReservedRanges`；2026-12-09 转正 132/133/222–225，2026-12-11 转正 138，2026-12-14 转正 192，**2026-12-27 转正 193/194**；此前为 88 活 + 43 预留） | 同上 |
| 扩展段 | 227..232：「操作队列通知、源仓库与自定源排序」6 活 0 预留（`kSettingsLayoutExtensionSegments`），不属于 14 段 | 同上 |
| 默认数组 | `base.dart` 233 项；末尾 `'0'/'0'/'2000'/'0'/''/'[]'` | `base.dart` |

### 101 计划：231 → 232（源仓库地址槽，2026-12-11）

用户明确要求「对应区域的用完了就增加槽位」，所以这是一次**正式的 R12 布局变更**，
不是私开槽位：

| 事实 | 值 | 证据 |
|---|---|---|
| 新槽 | **231** = 源仓库地址（`kSourceRepositoryUrlSettingIndex`），默认 `''` = venera 官方仓库 | `foundation/source_repository.dart`、`base.dart` 232 项 |
| 为什么不占预留 | 「其他/系统」219–225 **已零预留**（2026-12-09 转正后），14 段内没有合适空位；231 是扩展段尾 | `kSettingsLayoutReservedRanges` |
| 为什么不复用 221 | 221 是**派生槽**：每次保存都用 `ComicSourceSettings` 整份重编码，不在模型里的字段会被静默清掉（224 注释记过同一个坑） | `comic_source_preferences.dart` `_save` |
| 段名 | 「操作队列通知」→「**操作队列通知与源仓库**」（段名只用于文档与算术校验，不参与运行期判据） | `kSettingsLayoutExtensionSegments` |
| 版本章 | `'2'` → **`'3'`**（`kSettingsLayoutVersionV3`）；`kSettingsLayoutVersionV2` 保留为历史章 | 同上 |
| 迁移新分支 | `_SettingsLayoutKind.v2Layout`：`231+'2'` → 复制 0..230 + 226 盖 `'3'` + 231 取默认值；备份 `settings.pre-layout-v3.from-231.bak` | `settings_layout_migration.dart` |
| 导入 | `SettingsPackageLayout.previousV2Layout`（`231+'2'` 旧包）可识别并升级取值；231 槽对旧包 `covers=false`；**231 不进导入白名单**（换设备不一定适用） | `settings_layout_migration.dart`、`user_data_transfer.dart` |

⚠️ **232 只认 `'3'`**；`232+'2'`/`232+''` 等长度与章错配一律阻断留证。
`231` 已从「未知长度」变成「可升级的 57 布局」，任何把 231 写进阻断长度清单的
代码/测试都必须同步移除。

### 109 计划：232 → 233（自定源显示顺序槽，2026-12-12）

同样是**正式的 R12 布局变更**（用户 2026-12-11 授权「对应区域的用完了就增加槽位」），
不是私开槽位：

| 事实 | 值 | 证据 |
|---|---|---|
| 新槽 | **232** = 自定源显示顺序（`kCustomSourceOrderSettingIndex`），默认 `'[]'` = 安装顺序 | `foundation/custom_source_order.dart`、`base.dart` 233 项 |
| 存储形态 | jsKey 的 JSON 数组（不带 `custom_js_` 前缀）；空串 / JSON 坏 / 根非数组 / 元素非字符串一律回落安装顺序，**不抛错** | `CustomSourceOrder.read` |
| 为什么不占预留 | 14 段内已无可用的自定源归属预留（「其他/系统」零预留），232 是扩展段尾 | `kSettingsLayoutReservedRanges` |
| 段名 | 「操作队列通知与源仓库」→「**操作队列通知、源仓库与自定源排序**」（段名只用于文档与算术校验） | `kSettingsLayoutExtensionSegments` |
| 版本章 | `'3'` → **`'4'`**（`kSettingsLayoutVersionV4`）；`'3'` 保留为历史章 | 同上 |
| 迁移新分支 | `previousV3Layout`（232 + `'3'`）→ 复制 0..231 + 226 盖 `'4'` + 232 取默认值；**不需要重排**；备份 `settings.pre-layout-v4.from-232.bak` | `settings_layout_migration.dart` |
| 导入 | 232 不进导入白名单（与 231 同理：换设备的显示偏好）；旧包对它 `covers=false` | `user_data_transfer.dart` |

⚠️ **233 只认 `'4'`**；`233+'3'`/`233+''` 等长度与章错配一律阻断留证。`232+'3'` 是
现网用户盘的主升级路径（`_SettingsLayoutKind.v3Layout`），必须识别并升级为 233 + `'4'`。

## 按实际占用转正（2026-12-09 / 2026-12-11 / 2026-12-14 / 2026-12-27）

登记表此前把**已经在被业务读写**的槽记成「预留」，导致
`test/settings_layout_map_test.dart` 的 ④⑤⑦ 断言与实际不符。本次按用户指示
「根据实际来更新」把它们转正；**14 段覆盖区间与合计 131 完全不变**，所以没有在
226 之后追加任何补偿槽，也没有改 `kSettingsSlotCount` / 版本章。

| 槽 | 语义（占用方） | 转正前 | 转正后 |
|---:|---|---|---|
| 132 | JM 图片重组调度策略 JSON（`jmRecombineScheduleSettingIndex`，默认 `'{}'`） | 阅读器段预留首格 | 在用 |
| 133 | 阅读器图像管线策略新档（空串哨兵，但业务已取用） | 阅读器段预留 | 在用 |
| **138** | **本地收藏「源打开优先度」（`sourceOpenPrioritySettingIndex`，默认 `'0'` = 内置源优先）** | **收藏与查询段预留首格** | **在用（2026-12-11）** |
| 222 | 更新下载渠道（`kUpdateChannelSettingIndex`，默认 `''` = 正式档） | 其他/系统段预留 | 在用 |
| 223 | 引导完成标记（`kSettingsGuideCompletionSlot`） | 其他/系统段预留 | 在用 |
| 224 | 漫画源「停用/删除不再提示」（`confirmPreferenceIndex`） | 其他/系统段预留 | 在用 |
| **192** | **AI 工具与思考折叠显示（`aiToolRunFoldSettingIndex`，默认 `'1'`；空串视同开）** | **AI 段预留首格** | **在用（2026-12-14，112 号计划）** |
| **193** | **AI 使用 JS 自定源能力开关（`aiCapabilityJsSourceSettingIndex`，默认 `'0'` = 关）** | **AI 段预留** | **在用（2026-12-27，127 号计划）** |
| **194** | **给 AI 用的 JS 源 sourceKey 列表（`aiJsSourceKeysSettingIndex`，默认 `'[]'`；JSON 字符串数组，元素形如 `custom_js_wnacg`）** | **AI 段预留** | **在用（2026-12-27，127 号计划）** |
| 225 | 其他/系统段尾兜底位 | 其他/系统段预留 | 在用 |

段表算术：**98 活 + 33 预留 = 131**（`kSettingsLayoutSegments` 的 14 段；
「收藏与查询」4+1、「阅读器与图像」9+1、「AI」35+5、「其他/系统」7+0）。

**138 的取号理由**：收藏条目的打开优先度属于「收藏」模块，必须占**本模块段尾
预留**（057 R12）——「收藏与查询」段 135..139 里 135/136/137 在用、138/139 预留，
从低索引起的第一个预留槽就是 138，占用后 135..138 在用 + 139 预留，尾部连续。
默认值 `'0'`（内置源优先）；空串/脏值在读取端回落默认档
（`SourceOpenPriority.fromStorage`），并在进入「设置 → 本地收藏」时归一化落盘。

**192 的取号理由**：折叠开关属于本模块的「行为 / 显示项」，按 R12 占 **AI 段
（160..199）从低索引起的第一个预留槽**（192），占完是 160..192 在用 + 193..199 预留，
尾部仍连续。⚠️ 它的读取口径与 188 **故意不同**：**空串按「开」**——192 在 108 号扩容时
就是该段的空预留值，老用户盘上它早已存在且是 `''`（不是缺失项），改 `base.dart`
默认值只影响新装机与补齐缺失项。若沿用 188 的「空 = 关」，升级用户会等于功能没上线
（112 号计划 §3 P0 第 8 条）。归一化只在读取侧（`readAiToolRunFold`：只有精确 `'0'` 关），
盘上值不改写。

**193/194 的取号理由（127 号计划，2026-12-27）**：AI 接入 JS 自定源属于 AI 模块的
「新能力开关 + 行为数据」，按 R12 占 AI 段 192 之后紧邻的两个预留槽（193/194），
占完是 **160..194 在用 + 195..199 预留**，尾部仍连续；覆盖区间与合计不变，因此
**不升 `kSettingsSlotCount` / 版本章**。193 仅作总闸（只有精确 `'1'` 开，空串/脏值
算关）；194 是给 AI 用的 JS 源 `ComicSource.key` 列表（`custom_js_<key>`，保留大小写），
容错 JSON 数组（空串/坏 JSON/非数组/非字符串元素/非法形态一律回落空表，不抛错）。
「最终给 AI 用的 JS 源」= 193 开 ∧ 194 已选 ∩ 已安装且启用（按源显示名/key 排序），
见 `lib/foundation/ai/ai_js_sources.dart`。**关闭 193 不清空 194**；源临时停用/卸载
也保留勾选记录、重新启用后恢复。两槽没有旧索引来源：旧布局 / 227 旧最终包对它们
`covers=false`；231/232 旧当前布局包里它们还是预留空串，233 早期包也可能是空串。
`.picadata` 导入自 2026-12-30 起在白名单里恢复 193/194（`kUserDataImportableHighSettings`），
但对「空串」保留本机（不把本机已开启的 JS 自定源冲成默认），见
`user_data_transfer.dart` 的 `kUserDataImportableAiOrdinarySlots`；192（折叠）同型。

**为什么 222–225 要一起转正而不是只动 224**：段表要求「在用槽从段首连续排满、
预留紧跟其后贴段尾」。224 夹在 222/223 之后，只把 224 标成在用会把段切成
「在用–预留–在用–预留」，[SettingsLayoutSegment] 的 `activeEndSlot` /
`reservedStartSlot` getter 就失去意义。既然 222/223 本来就在用（只是登记成预留），
按「按实际占用更新」一并转正，是最小且自洽的解。

**零预留段怎么登记**：`kSettingsLayoutReservedRanges` 仍要求每段恰有一条登记，
「其他/系统」用空区间 `startSlot = 226 / endSlot = 225`（0 槽）表示；字段注释与
`slotCount` getter 已写明这个约定，`isSettingsLayoutReservedSlot` 的循环天然不命中。

**已知行为变化**：`isSettingsLayoutReservedSlot(222)` 随登记表变成 `false`，于是
`oldIndexOfNewSettingSlot(222)` 从 `null` 变为 `167`、`settingsPackageCoversNewSlot(222, 231)`
从 `false` 变为 `true`。**实际导入行为不变**——导入白名单是
`kUserDataImportableHighSettings`（108/137 + AI 160..194 + 227..230），222 不在其中，
`.picadata` 仍不会改动用户的下载渠道。这两点已在 `test/settings_layout_import_test.dart`
与本文件写明；将来若要把 222 加进白名单，必须先同步这里的说明。

## 迁移（`settings_layout_migration.dart`）

- 包布局判读：legacy（≤185）、legacyWithGuideMarker（186）、transitionIdentity（227 + `'a1'`）、**previousFinalLayout（227 + `'1'`）**、**previousV2Layout（231 + `'2'`）**、**previousV3Layout（232 + `'3'`）**、finalNewLayout（233 + `'4'`）；其余长度/章组合一律阻断（含 232 + 非 `'3'`、231 + 非 `'2'`）。
- 旧盘/镜像冷读：`prepareSettingsLayout` → 备份（`settings.pre-layout-v2.bak`、`settings.pre-layout-v2.from-a1.bak`、`settings.pre-layout-v2.from-227.bak`、`settings.pre-layout-v3.from-231.bak`、`settings.pre-layout-v4.from-232.bak`）→ 原子单次写 → 重写 prefs 镜像。
- 普通保存遇到空数组时沿用冷读的缺省语义。磁盘为 `[]` 时先查镜像，镜像也为空时使用带当前布局章的初始设置，避免把空版本章写进 233 项数组。严格读取仍按原有布局检查处理。
- 各升级分支的搬值规则不同：legacy（≤186）与 `'a1'` 按 90 条真映射**重排**；`'1'` 复制 0..225、`'2'` 复制 0..230、`'3'` 复制 0..231；三条「值已在新索引」的旧盘都只补更靠后的扩展槽默认值并盖 `'4'`。
- **226 只有迁移模块能写**：`readSettings` / `updateSettings` / `readDataFromJson` / `UserDataTransfer` / 任何 `normalize*` 一律不得写它。
- 233 新盘被旧二进制读到会按「不支持长度」阻断（不是兼容降级）；回滚 = 用备份恢复旧数组。

## 导入导出（`user_data_transfer.dart`）

- 导出：`.picadata` 中的 `appdata` 最多保留前 95 项公共设置。长数组另存为 `settings_without_credentials.v2.json`，完整去凭据副本保留原始长度、布局与版本章。旧接收端只覆盖公共前缀内允许恢复的项。新接收端核对省略标记、扩展布局与前缀，不一致时仅恢复有效的基础设置。仅处理内存副本，AI API Key 置空，OCR 只保留非凭据配置，含用户信息、查询参数或片段的接口地址清空。另写 `ai_credentials_omitted.v1` 以区分旧包的空值。未知布局或损坏的设置停止导出。备份仍可能含账号、Cookie、用户输入等隐私信息，并非加密包。新包导入时，已有 AI 密钥的设备保留对应的本机连接配置，已有的非空 OCR 配置也保留。没有标记的旧包沿用原覆盖规则，可能含明文凭据。
- 导入覆盖域：前缀 0..94（跳过保护表 `{22, 13, 90, 91}`）+ 高号白名单 `kUserDataImportableHighSettings`：`108, 137`、AI 普通槽 `160..179 / 184..194`、`181`（随标签族提交）、`227..230`；**231 源仓库地址、232 自定源顺序、222 更新下载渠道不进白名单**（换设备不一定适用的网络 / 显示偏好）。
- **AI 设置（2026-12-30）**：普通 AI 槽走 `normalizeAiImportedSettingValue`（`ai_settings.dart`；开关只认 `'1'`、192 只认 `'0'` 关、173 只收下拉 5 档或空串、177/179 必须是 JSON 对象、184/186 非法档位归默认 `'5'`/`'6'`、174/175/176 原样）；194 走 `normalizeAiImportedJsSourceKeysJson`（过滤 `custom_js_<key>` 形态 / 去重 / 排序）。不能安全采用的值（null）→ 保留本机并 warning。
- **提示词标签族 180/181/182/183**：180/182/183 是协调器 `settingsProtectedTagSlots`，不进普通 patch；模板合法时用 `appdata.settingsCommit.commitPromptTagPatch`（`reason: 'userDataImport'`）与 181 一并提交，放在普通 `_commitSettingsPatch` 之后（同队列串行）；模板 JSON 非法（`decodeAiPromptTags` 抛 FormatException）时整族保留本机并 warning，绝不只写 182/183 把初始化标记成已完成。受保护表 `kUserDataImportProtectedSettings` 自此只剩 `{22, 13, 90, 91}`（「绝不导入」），不再是标签三槽。
- 包布局决定覆盖：233 + `'4'` 新包可覆盖白名单高槽（含操作队列通知四槽与 AI 全段）；232 + `'3'`、231 + `'2'`、227 + `'1'` 旧包对**后追加**的扩展槽 `covers=false`（**保本机**），避免旧备份把新设置冲成默认。
- **旧包 × AI**：旧布局（≤186 / 227+`'a1'` / 227+`'1'` / 231+`'2'` / 232+`'3'`）有旧索引来源的 160..191 按旧索引映射恢复；192/193/194 无旧索引来源——旧布局 / 227 旧最终包 `covers=false`，231/232 旧当前布局与 233 早期包里的「预留空串」在导入侧也按保留本机处理（192/193 空串直接跳过；194 空串返回 null）；始终不会把本机 AI 设置冲成默认。
- 关键判据只用「原始包长度 + 索引查表」，**绝不用 mapped.length**（mapped 恒为 233，会假阳）。
- 旧 JSON 恢复入口 `Appdata.readDataFromJson` 沿用上次已保存的基线，由 `writeData` 写入本次差量。提交前不得把导入值登记为冷读基线，否则重启后会丢失这些变化。正式数据导入仍走 `UserDataTransfer`。

## 取号规则（057 登记表）

- 新设置优先占本模块段尾预留（`kSettingsLayoutReservedRanges`）；「其他/系统」段
  2026-12-09 起已零预留，该段的系统级新设置必须走 R12 布局变更；
- **AI 段 195..199 仍是预留**（192 于 2026-12-14 转正；193/194 于 2026-12-27 转正）；
- **扩展区 227..232 已全部占用**（227–230 操作队列通知、231 源仓库地址、
  232 自定源显示顺序）；再需追加时按 R12 走布局变更／新版本章，或把同功能的新项并进既有 JSON 槽；
- 登记表与统计见 `Z-plan/新需求-主线-第二十轮/057-计划-设置索引登记与取号治理.md` §5。

## 非内置源的设置面板（77 §11，2026-12-08）

与上面的 `settings` 位置槽位体系**完全无关**：非内置源（JS / 声明式）的设置是
**源自己声明的**，存在各自的源数据里，不占全局槽位。

| 事实 | 值 | 证据 |
|---|---|---|
| 面板组件 | `SourceSettingsList`（`lib/components/source_settings_list.dart`），朴素 ListTile | 同左 |
| 设置数据接口 | `SourceSettingsHost`（`lib/foundation/source_settings_host.dart`） | 同左 |
| JS 源存储位置 | `js_sources/<key>.data` 的 `settings` 键（**不是** `comic_source/<key>.data`） | `js_source/settings_bridge.dart` |
| 默认值口径 | `用户值 → default → 第一个选项 → 类型兜底`，UI 与 `load_setting` 共用 | `foundation/source_setting_declaration.dart` |
| 分流判据 | 只有 key 以 **完整** `custom_js_` 开头才走 JS host；声明式 `custom_<key>` 没有面板 | `comic_sources_settings.dart` 的 `nonBuiltInSettingsHostFor` |
| 内置源面板 | **零变化**：`_preferences()` 的定制项与内置源 `ExpansionTile` 均未改 | 同上 |
| `callback` 类型设置项 | **可执行**（77 §12，2026-12-09）：安装期只记 `hasCallback` 布尔，点击时按 `settings.<key>.callback` 运行期现取现调，超时 30s | `js_source/settings_bridge.dart` 的 `invokeSettingCallback` |
| 源没有设置项时 | **什么都不画**（2026-12-12 用户要求去掉「该源没有提供可调整的设置」那句灰字）：`emptyHint` 默认 `null` → `SizedBox.shrink()`，两页都不传；显式传 `emptyHint` 的调用方仍会看到说明（参数能力保留） | `SourceSettingsList.emptyHint` |
| ⚠️ 两种「空」不能合并 | **确实没有设置** → 不画；**安装信息还没装载完 / 查不到该源** → 调用方在构造面板**之前**单独渲染「设置项暂不可用 / 请重新安装」分支（`JsSourceSettingsHost.isAvailable == false`），与本组件的空态无关 | `comic_sources_settings.dart` `_nonBuiltInSettings`、`accounts_page.dart` `_settings` |

⚠️ 改这里时不要碰 `settings` 槽位表，也不要让面板写 `ComicSource.data` —— 源自己读不到那份。

### 设置声明「必须读全才能落盘」（2026-12-11，诊断）

**症状**：用户在设置里删除源 → 重新安装后，登录页仍显示「该源的设置声明与安装记录
不一致（源请求了未登记的设置项）……请重新安装该源」，重装无效，形成死循环。

**根因**：安装期用 `if (rawSettings is Map)` 读 `__jsSource.settings`，读不到时
**静默跳过**、照常写索引并报「安装成功」。索引里那份 `declaredSettings` 是运行期
`load_setting` 的**唯一**回退依据（`storage_handlers.dart`），写成空表即等于告诉运行期
「这个源没有任何设置项」；源的 `init()` 一旦 `loadSetting(...)` 就抛
`Setting not found`，引擎永远建不起来。四舍五入是「安装记录坏了，重装只是把坏记录再写一遍」。

**触发形态**（真实源都在）：
- `settings` 是 **getter**（`wnacg.js:762`），每次访问现取现建；
- 源的类字段初始化顺序：基类字段先跑，子类字段后才覆盖。
- ⚠️ **`init.js` 的 `ComicSource` 基类不得写 `settings = null;` 之类的类字段占位**
  —— 类字段是**实例自有属性**，会遮蔽子类原型上的 `get settings()`（JS 语义下
  自有属性优先）。2026-12-16 真机事故：wnacg 的设置声明被读成 0 项、网页登录地址
  退化成静态扫描的 `wn01.link`，根因就是基类这个占位。venera 的 ComicSource
  基类没有该字段。防回归守卫：`test/js_source_declared_settings_recovery_test.dart`
  的「init.js 基类」用例（读真实 `assets/js_source/init.js`）。

**现行约束（防回归）**：

| 约束 | 实现 |
|---|---|
| **源没有设置项 → 按空表正常安装**（不要中止） | `sources.dart` 的 `_settingsDeclarationState`：**看值不看属性**——没声明 settings 的源 `this.settings` 是 `undefined`（基类不再有占位），即「源没有设置项」 |
| **基类不得写 `settings` 类字段** | 会遮蔽 wnacg 式 `get settings()`；venera 原版无此字段。删掉后 `this.settings` 走原型 getter |
| 源**声明了** `settings` 但读不出来 → **中止安装**，绝不写空表 | `collectDeclaredSettings` 返回 null → 抛 `JsSourceError` |
| 声明了 `settings` 但里面没有项（稳定读到 `{}`）→ 按空表安装 | 冻结重读后仍为空对象才接受；首帧空、次帧有项的 getter 不会被误判 |
| 「完整」判据与 `loadSetting` 同口径 | `normalizeDeclaredSettings` + 同一个 `parseSourceSettings` |
| 老坏索引 **自愈**，不逼用户重装 | `load_setting` 自愈接缝 `recoverDeclaredSettings`（先问活引擎，再静态解析源文本） |
| `Setting not found` 必须能分辨三种真相 | 消息带括号诊断：无任何声明 / 有其它声明但缺这一项 / 声明算不出值 |
| 净化哨兵不能用 `static const Object()` | const 规范化会让源里任何 `Object()` 与它 `identical` 而被整项误删；改 `static final` |

⚠️ **为什么「没有 settings」不能当「读坏了」**（2026-12-12 真机事故）：`CCC追漫台` /
`H-Comic` / `hitomi.la` 等 **9 个源**本来就不写 `settings`，空表是它们的正确记录。
旧逻辑把「读到 0 项」一律当读失败 → 冻结重读 3 次 → 中止安装，用户看到「源全部装不上」。
两者的正确处置完全相反：**没有** = 正常安装；**有但读不出** = 中止（否则 `init()` 里
`loadSetting` 会永久抛 `Setting not found`）。

**自愈的静态解析器**：`parseDeclaredSettingsFromSource` 认 `settings = {...}` 类字段与
`get settings() { ... return {...} }` getter 两种形态，跳过 `String.raw\`...\`` 标签模板、
箭头函数、`function` 字面量，并登记 getter 体的字面量局部变量（`domainOptions`）。真机
`wnacg.js` / `jm.js` 实测分别解析出 4 项 / 7 项，与源声明逐项一致。

**验证**：`test/js_source_declared_settings_recovery_test.dart`（22 例，含 4 例
「没有 settings / 空 settings / 读不出 settings」的分支回归）。

## 漫画源页的分区与自定源登录入口（77 §14，2026-12-09）

`comic_sources_settings` 的 `build` 现在把两类源**明确分成两块**（此前 4 个内置源后面
直接跟 30 个自定源、中间零分界）：

| 事实 | 值 | 证据 |
|---|---|---|
| 分区标题形态 | `SettingsGroupHeader`（`settings_common_widgets.dart`）：浅色小字 + 上 20dp 留白，**不是** `ListTile`、不配主分割线 | 同左 |
| 标题条件渲染 | 「内置源」只在有可见内置源时画；「自定源（N）」整块（含标题）在无自定源时不画，只留一句「还没有自定源」 | `comic_sources_settings.dart` |
| 内置源面板 | **仍零变化**：`for (builtIn…) ExpansionTile(...)` 循环体逐字未改，diff 只在循环前插入一行标题 | 同左 |
| 自定源账号区 | `SourceActions.loginTile`（`components/source_actions.dart`，**漫画源页与账号页共用同一份**）：未登录且源有登录能力 → 一行「登录 ›」；已登录 → 状态行 + 「退出登录」行。**没有登录能力且未登录的源整块不画**（2026-12-12，见 77 §21；旧的 `JsAccountLoginSection` 薄壳已无引用，只剩历史文件） | 同左 |
| 登录页（唯一） | `pages/accounts/login_page.dart`；组合规则是纯函数 `buildLoginFormPlan(capability)`（77 §15） | 同左 |
| 能力获取时机 | 进登录页时解析**这一个**源：新装源纯内存读索引、老源建一次引擎现探并缓存。设置页 / 账号页的 `build` 不做批量探测 | `LoginPage._resolveCapability` |
| 「有没有登录入口」判据 | `sourceHasLoginEntry`（`js_source_login_page.dart`）：**不是** `source.account != null`（JS 源的 `AccountConfig` 无条件挂上）。JS 源看安装索引：`record.account != null` 或 `record.declaredCapabilities.contains('account')`；索引缺失 / 能力位为空（未知）一律**乐观给入口**，绝不误藏老源 | 同左；证据 `test/js_source_login_entry_test.dart` |
| 账号区是否显示 | `sourceShowsAccountEntry` 覆盖可登录、已登录、旧 Cookie 待验证三种情况，后两种始终保留清理入口 | 同左 |
| 退出登录 | `logoutSourceAccount` 等源退出完成，再并行清除该源 jar、源侧 `.data` 的 `account` 与移动端 WebView Cookie，最后通知并异步清探索快照。wnacg 1.0.6 的源退出只删 Cookie，宿主直接清理，避免初始化时联网刷新域名 | `js_source_login_page.dart` |
| 降级 | 能力读不到（`observed == false`）→ 一句「暂时读不到该源的登录方式」+「前往账号管理」；**一条表单都不画**（不按保守的 `hasLogin` 猜账密表单） | `LoginFormPlan.legacyAccounts` |
| `loginWithCookies` 提交 | 宿主**不写 Cookie**：按 `fields` 顺序整理 `values` 交给源的 `validate`（域名由源自己指定、自己跨域复制） | `pages/settings/source_cookie_login_dialog.dart` 的 `submitCookieLogin` |
| 登录成功镜像 | 源声明的校验成功后写登录标记，不写假账号名。wnacg 通过 Cookie 验证的新标记为 `verified_cookie` | `submitCookieLogin` / `submitFreeCookieLogin` |
| 兜底网页登录与粘贴 | 两条路径共用 `checkFreeCookies`。wnacg 点「我已登录」时先识别当前网页的同站退出链接或「我的空间」账号区与退出控件。取 Cookie 前后核对网页快照，按实际站点归档。**wnacg 官方域（`wnacg.com` / `www.wnacg.com` / `m.wnacg.com`）的 Cookie 写父域 `.wnacg.com` 并清理三域旧 host-only 副本**（2026-12-15，107 §11：登录在 www、源 `baseUrl` 默认请求裸域，host-only 在裸域请求上丢失）；非官方镜像与其它源仍 host-only。没有当前页身份证据时，仍请求收藏夹表单，跳转、访客页和未知页面均无法确认。粘贴 Cookie 只走收藏夹表单检查。其他源沿用站点可达检查与兼容标记，不保证身份已验证 | `comic_source/js_source/cookie_login_probe.dart`、`pages/settings/source_cookie_login_dialog.dart` |
| wnacg 旧数据 | 读入只有 `logged_in` 且无账号或名字依据的旧记录时，改为 `unverifiedCookies`，保留 jar，显示「登录状态未验证」和「清除 Cookie」。重新验证或退出后清除该标志 | `ComicSource._restoreWnacgAccount` / `SourceActions.loginTile` |

「没声明」与「不知道」必须分开：`const JsAccountCapability()` 的 `observed` 默认 `true`
（= 探测过、源就是没声明）；「未知」显式表达为 `observed == false && isEmpty`（`isUnknown`）。

## 漫画源页整体对齐 venera（2026-12-09，接 77 §14）

用户拿 venera 的源页并排对比后提了五点；本节的**当前形态**以此为准（77 §14 描述的
「展开区里平铺三种登录入口」已被取代）。

| 事实 | 值 | 证据 |
|---|---|---|
| 页面结构 | `添加自定源`（顶部）→ `默认搜索源` → `关联页面可见性与顺序` → `内置源`分组 → `自定源（N）`分组 | `comic_sources_settings.dart` 的 `build` |
| 添加入口内容 | ~~只有一条「添加自定源 ›」~~ → **2026-12-11（101 计划）改为 venera `buildCard` 的完整形态**：标题行（`dashboard_customize`）+ URL 输入框（右侧 ✓ 直接下载安装）+ 四个 `FilledButton.tonalIcon`（漫画源列表 / 使用配置文件 / 帮助 / 检查更新）。四个按钮都接真实能力，详见下方「漫画源页顶部添加区」 | `comic_sources_settings.dart` 的 `_addSourceSection` |
| 源标题行 | 名字 + **版本徽章** + **圆形启用开关** + **编辑/更新/删除**三个图标按钮（**三按钮只属于自定源**）；点名字展开内容。开关**不配**「已启用 / 已停用」文字（2026-12-09 用户要求去掉，状态由 `Semantics(toggled)` + `Tooltip` 承担） | `components/source_entry.dart` 的 `SourceEntryHeaderRow`（2026-12-10 从页面私有类上提为公共组件） |
| 折叠策略 | **内容默认折叠**（自定源可达 30 个），标题行仍是 venera 形态。不用 `ExpansionTile`（trailing 只有一个位置），手写标题行 + 条件渲染 | 同左，`_expanded` 持有展开状态 |
| 单行 / 双行（2026-12-09 改为**按源实测**） | 用 `TextPainter`（带当前 `textScaler`）量名字与徽章宽度，加固定开销（左 16 + 名字徽章间 8 + 徽章与 trailing 间 16 + 开关 48 + 间距 6 + 三按钮 120 + 余量 4）与 `constraints.maxWidth` 比，塞得下就单行。**没有固定屏宽阈值**：短名（カドコミ）360dp 即单行，长名（12 字）411dp 仍降级——同一列表行高不一致是**有意**的，用户已明确接受 | 同左 `build` 的 `LayoutBuilder` |
| 降级双行结构 | 第一行：名字 + 开关；第二行：**版本徽章（左）+ 三个按钮（右）**，同一 `Row`。内置源没有三按钮，不会出现"只剩徽章的空第二行"（徽章收回第一行，`subtitle` 保持 null） | 同左 `stackedTitle` / `stackedBottomRow` |
| 紧凑尺寸 | 三按钮 **40×40**（`tapTargetSize: shrinkWrap` + `padding: zero` + `constraints(min 40)` + 图标 20 + `visualDensity: standard`）；版本徽章字号 **11**（下限）、内边距 6/1、圆角 6；开关视觉 **36**（`compactSmall`）而热区仍 48 | `SourceEntryActionButton`、`SourceHeaderLayoutMixin`、`CircularIotToggleSize.compactSmall` |
| ~~窄屏（< 420dp）固定阈值~~ | **已废弃**（2026-12-09）：原「开关与三按钮从 trailing 降到 subtitle、徽章换第二行」的固定阈值判据被按源实测取代 | — |
| 内置源版本徽章 | 内置源没有"源版本"，显示**应用自身版本**（`package_info_plus`，读不到时留空，绝不写 `0.0.0`） | `packageVersion` / `primePackageVersion` |
| 登录入口 | 自定源展开区的账号区 = `SourceActions.loginTile`（两页共用）：有登录能力 → 一行「登录 ›」直接进登录页；已登录 → 状态行 + 「退出登录」；**没有登录能力且未登录 → 整块不画**（2026-12-12 用户要求，见 77 §21） | `sourceHasLoginEntry` / `sourceShowsAccountEntry` → `openSourceLoginPage` |
| 能力探测时机 | 进登录页时解析**这一个**源（新装源纯内存、老源建一次引擎并缓存）；设置页 build 不探测 | `LoginPage._resolveCapability` |
| 登录态判据 | `sourceAccountLoggedIn`：本地 `token` **或** 源侧 `.data['account']` | `js_source_login_page.dart` |
| 退出登录 | 两页共用 `jsAccountOperations`，同源提交和退出互斥，等待时显示进度。JS 源不参加内置源的自动签到调度 | `logoutSourceAccount` |
| 停用确认 | 标题行开关关掉时弹「停用『X』？」+ **不再提示**勾选；正文即原先页顶常驻的那段说明（常驻说明已删除） | `_confirmOnce` / `disableSourceConfirmMessage` |
| 删除 | 二次确认（**同样有"不再提示"**），文案写明「下载的漫画、收藏、历史与设置全部保留」；实际只调 `JsSources.remove`（删 `.js`/`.data`/cookie 目录 + 索引）再 `refreshJsSourceRegistrations` | `_removeSource` / `removeSourceConfirmMessage` |
| 「编辑」 | JS 源：只读展示源文件路径 + 前 40 行 + 「用重新安装的方式改」的说明，**不提供原地写回**（写回不会更新安装索引里的版本 / 能力声明）。内置源：弹框说明它没有源文件 | `_showSourceCode` / `_editSource` |
| 「更新」 | 用 `JsSourceRecord.url`（安装时的来源地址）下载新 `.js` → 先静态读新文件的 `key`，与当前 key 不一致就整体拒绝 → `JsSources.install` 覆盖。**没有 `url` 就如实说无法更新**，不猜仓库 | `_updateSource` / `declaredJsSourceKey` |
| 版本比较 | 自写 `compareSourceVersion`（点分逐段）；**不用** `AppUpdateVersion`——那是应用发版用的严格 SemVer，遇到来源常见的四段 `1.0.6.1` / 两段 `1.1` 会抛 | 同左 |
| 「不再提示」存哪 | **settings 224 槽**（`confirmPreferenceIndex`），逗号分隔的稳定 ASCII 键（`disableSource` / `removeSource`），默认 `''` | `ConfirmSkipped` |
| 为什么不塞进 221 | 221 是**派生槽**：每次保存都用数据模型重新编码、导入时整份重算，不在模型里的字段会被静默清掉 | `comic_source_preferences.dart` / `user_data_transfer.dart` |

⚠️ 224 原是「其他/系统」段的预留槽（owner 含"漫画源管理"，默认 `''`）。**2026-12-09
已按实际占用转正**（见下节「按实际占用转正」）：`kSettingsLayoutSegments` 的
「其他/系统」段 219–225 全部计入在用槽，`kSettingsLayoutReservedRanges` 对该段登记
空区间（`226..225`，0 槽）。`test/settings_layout_map_test.dart` 的 ⑤ 已改为
「默认非空的槽不得留在预留表」，不再是「预留槽默认必须为空」。

## 漫画源页顶部添加区与源仓库（2026-12-11，101 号计划）

用户要求把 venera「主页 → 漫画源」顶部那块整块搬过来，并加上「检查更新」。改动前这里
只有一条「添加自定源 ›」，理由曾是"本仓没有源仓库 / 源文档 / 批量更新来源"——这三样在
本次全部补齐。

| 事实 | 值 | 证据 |
|---|---|---|
| 顶部块形态 | venerate `buildCard`：标题行 + URL 输入框（右侧 ✓）+ 两行 `Wrap` 的四个 tonal 按钮 | `comic_sources_settings.dart` `_addSourceSection` |
| 源仓库地址 | **venera 官方** `https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/index.json`（与 venera `appdata.dart:370` 逐字一致） | `source_repository.dart` `kDefaultSourceListUrl` |
| 仓库地址存哪 | **settings 231 槽**（`kSourceRepositoryUrlSettingIndex`，默认 `''` = 官方）；脏值 / 非 http(s) 一律回落官方 | 同上；布局变更见下文 |
| 仓库 JSON 协议 | **数组**，每项 `key / name / version / fileName / url? / description?`；缺 `key` 或重复 `key` 的条目丢弃，根不是数组才抛 | `parseSourceRepository` |
| 下载地址拼接 | venera 的「最后一个斜杠 + 文件名」，**并补了它没处理的边界**：末尾带斜杠的目录直接追加、末尾不带斜杠的目录补 `/`、只有主机名的地址补 `/` | `resolveRepoSourceUrl` |
| 仓库列表页 | 独立页 `pages/settings/source_repository_page.dart`（Repo URL 输入框 + 帮助 / 刷新 + 每项「安装 / 更新 / ✓」） | 同左 |
| 检查更新三态 | `-1` 网络/格式错误、`0` 无更新（或本机没装源）、`>0` 有 N 个；确认框列出「名字：当前 → 新版本」，逐条升级、单条失败不中断整批 | `SourceActions.checkSourceUpdates` / `checkSourceUpdates` |
| URL 直装 | 输入框 ✓ / 回车 → `fetchSourceText` + `JsSources.install`；**安装前二次确认**「JS 源是第三方代码…」 | `SourceActions.installSourceFromUrl` |
| 帮助 | venera JS API 文档（本仓无独立源文档，用户写的源就是 venera 格式） | `kSourceRepositoryHelpUrl` |
| 「使用配置文件」 | `JsSourcesPage`（原有「从文件导入」）；页内第三条入口改为「从源仓库安装」 | `js_sources_page.dart` |

**登录 / 租户隔离前提**：仓库页的「已安装」判据只查 `JsSources.index`，不读网络，
装完后 `setState` 立刻变 ✓；返回上一页时调用方**无条件**重画（不依赖跨页标志）。

## 账号管理页复用漫画源页的源入口（2026-12-10，99 号计划）

账号页自此与漫画源页**共用同一套源入口组件与同一份动作实现**。仍需记住的事实：

| 事实 | 值 | 证据 |
|---|---|---|
| 分组 | 分段控件 → 「内置源」组（账号块）→ 「自定源（N）」组（完整源块）。分组标题是 `SourceSectionHeader`（**不是** `SettingsGroupHeader`，后者已不存在） | `accounts_page.dart` `_buildRows` |
| 内置 / 自定判据 | **以 `custom_js_` 前缀为准**：非 JS 源一律按内置源（账号块）处理。原因是测试与宿主会塞匿名源（`ComicSource.named`），它们不在 `ComicSource.builtIn` 白名单里也不是 JS 源 | `accounts_page.dart` `_isBuiltInSource` |
| 自定源呈现 | 标题行（`SourceEntryCompactHeaderRow`，开关经 `switchBuilder` 由账号页提供）+ 账号区（`SourceActions.loginTile`：登录 › / 已登录 + 退出登录）+ `SourceSettingsList` + 尾分隔线；与漫画源页唯一差别是开关的持有者 | 同左 `_CustomSourceTile` |
| 三按钮归属 | 编辑 / 更新 / 删除 / 启用 全部走 `SourceActions`（与漫画源页同一份），确认文案、「不再提示」、更新前 key 校验都不可能有第二套 | `components/source_actions.dart` |
| 滚动弹回 | **不再靠固定行高**：列表不传 `itemExtentBuilder`，改为 `ScrollMetricsNotification` 上按"当前视口第一行 + 行内偏移"重新定位。`_rowExtent` 只做**反查行号的估算** | `accounts_page.dart` `didChangeScrollMetrics` |
| 内置源行展开 | 标题行（40dp + 分隔线 1dp）是**整行点击区**，点它展开/折叠正文（`AnimatedSize`，自然高度）。默认折叠：一屏能扫过所有源的登录态。展开状态存在页面级 `Set<String> _expandedBuiltIns`（按 `source.key`），滚出缓存区再回来不丢 | 同左 `_expandedBuiltIns` / `_AccountSourceTile` |
| ⚠️ 折叠态高度恒定 | 折叠时**完全不构建正文**（`SizedBox.shrink()`），行高精确 41dp 且不含任何异步内容 —— 这是「加载完成不推动滚动位置」的前提。展开态才按自然高度渲染 | 同左 |
| ⚠️ 点击冲突 | 标题行 `InkWell` 包住整行，内层 EH 表里站切换（`AnimatedSegmentedControl`）在手势竞技场先消费 tap —— 点「表站/里站」只切站、不展开 | 同左，有测试锁定 |
| ⚠️ 监听位置 | `NotificationListener<ScrollMetricsNotification>` 必须包在 `Scaffold` **外面**；直接顶着 `ListView` 会让列表「向下滑能滚、向上滑无响应」 | 同左 `build` |
| ⚠️ 上下文 | 页面 State 取不到列表的 `Scrollable`（`Scrollable.maybeOf(context)` 返回 null），要用 `notification.context.findAncestorStateOfType<ScrollableState>()` | 同左 |

待验证 / 前提变化时须回看：**若引入非 JS 的第三方源（如声明式源的账号区）必须把
`_isBuiltInSource` 改成显式白名单**，否则它会落进内置源块、拿不到版本徽章与设置项。

### 已知边界 / 未做

- **真机未验**：窄屏 360dp × 2× 字号是测试环境实测无溢出；深色主题与桌面分栏未做
  视觉复核。
- **源「编辑」是只读**：venera 提供原地编辑 `.js` 并重载。本仓没有"重装同一 key 的
  已装源"入口，写完会立刻产生"文件与索引不一致"，所以只给查看。
- **源「更新」依赖源作者在文件里写 `url`**：没有 `url` 的源无法在线更新（如实提示）。
  批量检查更新由「检查更新」按钮承担（101 计划，见下节），走的是**源仓库版本表**，
  与单源的 `url` 是两条独立来源。
- **内置源没有编辑/更新/删除按钮**（2026-12-09 用户要求，推翻旧的"保留位置"决策）：
  内置源的代码在应用内，没有可操作的安装文件，三个按钮对它只有噪声。因此
  `_editSource` / `_updateSource` / `_removeSource` 的内置源分支**已无调用入口**
  （方法内的内置源分支暂留作防御，不是活路径）。开关仍保留，内置源可以启用/停用。
- **单行 / 双行的判据依赖 `ListTile` 的默认内边距**：估算公式里的 16 / 8 / 16 / 24
  等常数是按 M3 `_LisTileDefaultsM3` 实测反推的。**如果将来给这一行自定义
  `contentPadding` 或改主题的 `listTileTheme`，必须同步改公式**，否则判据会偏保守或偏激进
  （表现为"明明放得下却降级"或"降级了没生效、名字被截断"）。
- **账号页自定源的行高是估算**（99 号）：`_rowExtent` 给自定源一个固定上界，
  `didChangeScrollMetrics` 按它反查"视口第一行"，所以内容变化后的锚点可能偏一行——
  阅读位置仍保持，只是锚点不是视觉最正的那行。要精确就得给列表加行高登记表
  （布局后回报实测高度），收益不足以抵消复杂度。

## 测试

| 范围 | 文件 |
|---|---|
| 布局/常量/白名单 | `test/settings_layout_map_test.dart`、`settings_layout_constants_test.dart` |
| 折叠开关 192 的读取口径（2026-12-14，112 号） | `test/ai_tool_run_fold_setting_test.dart`（`'0'` 关 / **空串开** / `'1'` 开 / 脏值开；短盘不越界；常量 = 192） |
| 迁移 | `test/settings_layout_migration_test.dart`、`wiring_test.dart`、`journal_test.dart`、`blocked_gate_test.dart` |
| 导入导出 | `test/settings_layout_import_test.dart`、`test/user_data_transfer_test.dart` |
| 写盘+重启冒烟 | `test/settings_layout_smoke_test.dart`（含 57 计划 F6 四槽用例） |
| 空配置首次保存与旧 JSON 恢复 | `test/settings_cold_start_seed_test.dart`、`test/reader_large_image_policy_persistence_test.dart`。恢复前先写入不同值，恢复后核对磁盘、偏好镜像和重读结果，见 [41 号计划 §13](../计划/round-01/41-计划-阅读器设置持久化修复.md) |
| 操作队列通知四槽 | `test/operation_queue_notification_settings_test.dart`、`test/settings_operation_queue_notification_page_test.dart` |
| 非内置源设置面板 | `test/source_settings_list_test.dart`（组件与回退链）、`test/source_settings_wiring_test.dart`（落盘 / `load_setting` / 设置页分流 / 账号页判据） |
| 漫画源分区与能力入口 | `test/js_source_login_form_plan_test.dart`（`buildLoginFormPlan` 的组合规则：三种能力的任意组合 / `observed == false` 不画表单 / Cookie 非空不画账密框）、`test/comic_source_settings_capability_test.dart`（分区标题 / 登录页一步直达 / 各组合的界面结果 / 内置源零变化）、`test/js_cookie_login_test.dart`（Cookie 字段顺序与 `validate` 协议） |
| 账号页复用源入口（2026-12-10，99 号） | `test/accounts_page_source_groups_test.dart`（分组顺序 / 自定源元素齐全 / 三按钮真可用 / 两页几何一致 / 内置源零变化 / 混合列表上滑 / 登录态翻转不移动位置）、`test/accounts_page_scroll_stability_test.dart`（防弹回） |
| wnacg 访客、旧标记与网页登录确认（77 §23–24） | `test/js_wnacg_account_test.dart` 覆盖访客、会员快照、站内切页重试、域名校验、跳转提示、异常、重载、清理与同源防重 |
| wnacg 官方域 Cookie 父域（2026-12-15，107 §11） | `test/js_wnacg_cookie_domain_test.dart`（三官方域互读 / `domain == '.wnacg.com'` / 网页登录与粘贴两条入口 / 自定义镜像与其它子域及非 wnacg 源保持 host-only / 旧 host-only 三域清理 / `PersistCookieJar` 重启重载）；`js_wnacg_account_test.dart` 的 `m.wnacg.com` 登录断言已按父域行为更新 |
| 登录入口判据 / 退出登录（2026-12-12，77 §21） | `test/js_source_login_entry_test.dart`（判据六形态 / 已登录必显示 / 退出登录调 logout + 清 jar / 漫画源页界面 / 登录页空能力说明 + 返回）、`test/js_webview_login_domain_acquire_test.dart`（网页登录地址四级全空时现建引擎读 baseUrl） |
| 对齐 venera 的标题行 | `test/comic_source_settings_venera_test.dart`（添加入口位置 / 版本徽章 / 开关 / 三按钮 / 删除确认文案 / 不再提示 / 版本比较与 key 解析） |
| 源仓库与检查更新（2026-12-11，101 号） | `test/source_repository_test.dart`（协议解析 / 拼接边界 / 版本比较 / 检查更新三态 / 条目状态 / 231 槽落盘） |
| 标题行紧凑化（2026-12-09） | `test/comic_source_settings_header_compact_test.dart`（内置源无三按钮 / 三按钮 40dp / 徽章字号 11 / 开关视觉 36 热区 48 / 无「已启用」文字但 Semantics+Tooltip 仍在 / 单行双行按源名实测分流 / 降级形态徽章与三按钮同行 / 320dp×2× 不溢出） |
| 生产级停用→持久化→重启 | `test/round19_source_management_ui_workflow_test.dart`（真实 `App.init`；标题行开关 + 确认框） |

## 已知边界

- 操作队列通知四槽的**下拉 UI 交互**（完成停留时长/位置偏移）只有控件存在断言，值写入由组件/常量测试覆盖；
- 旧 227 盘真机冷启动升级、设置页改值后真机即时生效、debug/profile 构建冒烟、深色/320dp/2× 字号表现均未验（记在 `交接待办.md`）。
- 非内置源设置面板：`callback` 类型已可执行（77 §12），但**同步死循环型 callback 拦不住**——JS 跑在 UI isolate，`Future.timeout` 只放弃等待、无法中断；源自己 `UI.showMessage` 与面板提示会连弹两条。声明式源暂无设置协议；JS 源经引擎 `saveData()` 写回的分支依赖真实引擎，测试环境只覆盖宿主直写（77 §11.7）。
- 自定源按能力给入口（77 §14 / §21）：**真机未验**。判据看安装索引的
  `declaredCapabilities`（老索引为空数组时按「未知 → 乐观给入口」）；退出登录会清
  `cookieJarFor(jsKey)` 里宿主写入的 Cookie——这两条都只有真机才能确认真实盘形态与
  站点侧登录态是否真的解除。ehentai 的 Cookie 登录需真机点一次（`validate` 会发
  `forums.e-hentai.org` 请求，测试环境无法覆盖）；`loginWithCookies` 的域名由源自己
  决定。通用兜底入口使用用户确认的域名；wnacg 网页确认可接受原站点、同主机的 HTTPS 升级及 `wnacg.com`、`www.wnacg.com`、`m.wnacg.com` 间的 HTTPS 别名。wnacg 官方域的 Cookie 统一写父域 `.wnacg.com`（2026-12-15，107 §11），写入后清理三域旧 host-only 副本；非官方镜像仍按实际采集主机 host-only。真机验证（2026-12-15，107 §11.5/§12.6）：重登后 wnacg 收藏夹列表可列出、点进「萝莉」夹可见条目与封面；移动版账号页控件、源配置域名、空收藏夹与退出登录、其它收藏夹与翻页仍待真机验证（源 1.0.6 的 `loadComics` 模板 404 在「萝莉」夹未复现，其它 URL 未逐项核对，宿主仍不兼容）。移动端仍沿用 `deleteAllCookies()`，可能影响同一 WebView 存储内的其他站点。
- 漫画源页对齐 venera 后：**真机未验**（窄屏只到测试环境的 360dp × 2× 字号无溢出断言）；「不再提示」占用 224 槽使
  `test/settings_layout_map_test.dart` 的预留槽默认值断言变红，需把 224 从"必须为空"里排除——**该测试由设置槽位模块维护，本任务未改它**。
