状态: 持续中
类型: 计划
涵盖: AI 接入 **JS 自定源**——`search_online` 搜索、`get_comic_detail` 详情、`download_comic` / `AiDownloadQueue` 下载；AI 设置页「JS 源」能力开关与源多选底部面板；「#搜绅士」来源标签；来源可见性/范围/展示层的动态 JS 源。
创建时间: 2026-12-27 15:05
最后修改时间: 2026-12-27 16:06
关联计划: [123 · AI 接入统一详情](123-计划-AI接入统一详情.md)、[125 · AI 下载支持 pixiv 与 komiic](125-计划-AI下载支持pixiv与komiic.md)、124 §124.19（JS 源可反搜·仅对应源）

# 127 · AI 接入 JS 源（搜索与下载）

## 127.0 背景与用户定调（2026-12-27）

用户 fork 会话，专门负责「AI 接入 JS 源」：**先从搜索和下载入手**。

- AI 设置页「能力开关」里加 **JS 源** 的能力开关 + 二级选项；**JS 源多** → 点击弹**底部悬浮面板**让用户勾选「哪些 JS 源给 AI 用」。
- 「#搜xxx」不逐源加；只留一个 **绅士漫画** 的来源标签（`#搜绅士`，图一橙框位置）。
- **JS 源不在 R18 开关范围内**（`isSourceListed` 对非内置 key 恒 true，保持）。
- 详情（统一入口）前置已做 —— `fetchOnlineComicDetail` 已支持 `isJsSourceKey`（`runtime.detail` → `onlineComicDetailFromJs`，`rawDetail` = `JsComicDetail`）。

## 127.1 现状（2026-12-27 摸底，HEAD f65d615）

| 层 | 现状 |
|---|---|
| `lib/foundation/ai/ai_sources.dart` | `aiSources` 仅 6 个内置源；`normalizeAiSource('custom_js_wnacg')` → null → 三工具全回 `unsupported source` |
| `tools/search_online_tool.dart` | schema enum 6 源；execute switch 走 6 个内置网络（`PicacgNetwork().search(...)` 等）→ **无 JS 分支** |
| `tools/get_comic_detail_tool.dart` | 源校验 `normalizeAiSource`；`id` 正则 `^[a-zA-Z0-9_-]+$`；`aiComicDetailJson` 只有 6 源分支 |
| `tools/download_comic_tool.dart` | `aiDownloadableSources` = 6 源白名单；execute switch 按 raw 类型（`PicacgComicItem` 等）→ 无 `JsComicDetail` 分支 |
| `ai_download_queue.dart` | `startDownloadWithReason` switch 6 源；`:224` `newItems.where(isSupportedAiSource)` 会把 JS 源结果项过滤掉 |
| `ai_conversation.dart` `_orderedAiSources` | 固定 6 源 → `constrainAiToolSchemasBySources` 的 enum / `disallowedSearchSourceResult` 白名单 / `effectiveAllowedSearchSources` / `scopeTagNames` 回显 / `turn_context.online_sources` |
| `ai_prompt_tags.dart` | `aiPromptSourceTagToSource` 仅 6 源；`#搜xxx` 之外要加 `#搜绅士` → `custom_js_wnacg` |
| 展示层 | `ai_chat_page.dart:5882`、`ai_item_list_page.dart:102`、`ai_conversation_store.dart:385` 等 6 源 switch（来源名/图标/颜色） |
| `ai_result_item.dart:214` / `ai_cover_owners.dart` / `ai_conversation.dart:472,502,510,588` | 走 `normalizeAiSource` 校验 → JS 源被拒 |

## 127.2 方案

### A. 数据：AI 的 JS 源集合（`ai_js_sources.dart` 新文件 + settings）

- settings 新槽（AI 段预留位）：**193** `aiCapabilityJsSourceSettingIndex`（0/1，能力开关，默认 `0`）；**194** `aiJsSourceKeysSettingIndex`（JSON 数组，选中的 JS 源 **sourceKey**，默认 `'[]'`）。
- 新 `lib/foundation/ai/ai_js_sources.dart`：
  - `isAiJsSourceKey(String sourceKey)` —— `custom_js_<key>` 形态；
  - `aiJsSourceKeyWasEnabled(String sourceKey)` / 读 193+194 → 当前「给 AI 用的 JS 源」= 开关 on 且 194 里选中 且 源已安装（`ComicSource.find` 有）且已启用；
  - 未选中 / 开关 off → JS 源不进 AI 源集合。
- `ai_sources.dart`：`normalizeAiSource` 接受 `custom_js_<key>` 原样（保留大小写）；`isSupportedAiSource` 语义 = 内置 6 源 或 合法 JS 源 key（**不**要求已选中——选中/开关在可见性层做）。注意 `.toLowerCase()` 不得破坏 JS key 大小写（比较时单独处理）。

### B. 可见性 / 范围

- `_orderedAiSources`（常量 6 源）→ 动态 `orderedAiSourceKeys()`：内置 6 源（保持原顺序）+ **选中且可用的 JS 源**（按源名/ key 排序）。
- `_visibleAiSourceKeys()`：内置可见（R18 过滤）∪ 当前 AI 的 JS 源（R18 不影响 JS 源）。
- `constrainAiToolSchemasBySources` / `disallowedSearchSourceResult` / `effectiveAllowedSearchSources` / `scopeTagNames` / `turn_context.online_sources` 都改用动态列表。
- 新增能力开关关闭时：JS 源不出现（等价于没选）。

### C. `search_online` JS 分支

- schema enum：静态 6 源 + 动态 JS 源（schema 构造处 / `constrainAiToolSchemasBySources` 收窄时）；description 提示可用 JS 源 key。
- execute：JS 分支 → `ComicSource.find(source)` → 校验 enabled / 登录 → `searchPageData.openSession(SearchQuery(keyword, option: data.defaultOption, jsOptions 默认))` → 第 1 页 → 映射 `_baseComicJson` 形态（`id` / `title` / `author` / `coverUrl` / `tags` / `pageCount` if any）→ 返回 `{source, page, maxPage?, items}`；失败文案沿用统一风格。

### D. `get_comic_detail` 放行 JS 源

- 源校验 `normalizeAiSource` 现在认 JS 源；
- `id` 正则：JS 源 id 可能含非 `[a-zA-Z0-9_-]`（先看真实 JS id；必要时先用 `JsComicIdentity.comicIdOfTarget` 归一 / 放宽 JS 分支）；
- `aiComicDetailJson`：加 JS 源 JSON 形态（参考 `JsComicDetail` 字段；与内置源形态对齐/说明）；
- `include_cover` / `ai_cover_loader`：JS 封面 URL 是否需 headers（若已通用则无需改）。

### E. `download_comic` + `AiDownloadQueue`

- `aiDownloadableSources`：6 源 → 6 源 + 合法 JS 源（动态判断）；
- `download_comic.execute`：`raw is JsComicDetail` → `OnlineDownloadManager.instance.enqueueJsSource(runtime, detail, chapterIndexes: …)`；runtime 经 `acquireJsRuntime(jsKeyOfSourceKey(source))`；
- `AiDownloadQueue.startDownloadWithReason` 加 JS 分支（同源）；
- `ai_download_queue.dart:224` 的 `isSupportedAiSource` 过滤要能放行 JS 结果项。

### F. 展示层（6 源 switch）

- `ai_chat_page.dart`、`ai_item_list_page.dart`、`ai_conversation_store.dart`、`display_result_list_tool` 的 enum / 来源名 / 图标 / 颜色：JS 源 → 用源显示名（`ComicSource.find(key)?.name`）与通用图标/颜色。

### G. AI 设置页 UI

- `pages/settings/ai_settings_page.dart` 能力开关区（「在线搜索」附近/后面）加：
  - 开关：`JS 源`（`aiCapabilityJsSourceSettingIndex`，默认关）；
  - 开启后缩进二级项（参考「允许AI自动下载」的 `Padding(start: 32)` 样式）：`选择 JS 源（N）` → onTap → **底部悬浮面板**（`showModalBottomSheet`）：列出已安装 JS 源（显示名 + key，已选打勾），多选 → 保存 194；全选/清空；无 JS 源时说明；
  - 关掉开关 → JS 源不进 AI 源集合（选择记录保留）。

### H. `#搜绅士` 来源标签

- `aiPromptSourceTagToSource` 加 `'搜绅士': 'custom_js_wnacg'`（绅士源 key）；其余 JS 源不加 `#搜xxx`。
- 可见性：`visibleAiPromptSourceTagNames(isListed)` 用 `isListed('custom_js_wnacg')`（非内置 → 恒 true；无绅士源时该 tag 选中也只是「搜不到」——可选：无该源时过滤掉，实现时定）。

## 127.3 验收（草）

- `dart analyze lib` 0；
- 新测：JS 源识别/选中集合/开关；`search_online` JS 分支（假的 searchPageData → 结果）；`get_comic_detail` JS；`download_comic`/队列 JS 入队；设置页 UI（开关 + 面板 + 多选保存）；`#搜绅士` 标签；
- 回归：AI 相关既有测试（`ai_*`、`search_online` 等）。

## 127.4 执行记录：基础层（A/B/G/H）（2026-12-27）

本轮只做基础层：源身份/设置/可见性/设置页 UI/`#搜绅士`。搜索 `search_online`、详情 `get_comic_detail`、下载 `download_comic` / `AiDownloadQueue`、展示层 6 源 switch 的 JS 分支全部留给下一轮（本轮不改对应工具文件）。

- **问题**：`normalizeAiSource` 只认 6 个内置源 → 任何 `custom_js_<key>` 都被判为不支持源；`_orderedAiSources` 恒为 const 6 源 → schema enum / dispatch 白名单 / 有效来源 / 气泡回显 / `turn_context.online_sources` 都看不到 JS 源；设置页没有「给 AI 用哪些 JS 源」的入口；`#搜绅士` 未映射；`ai_conversation_store._serializeAllowedSources` 的本地 6 源排序白名单会把 JS 源从长期来源限制里静默丢掉；193/194 在设置布局登记表里仍是预留槽。
- **方案**：
  - 193 `aiCapabilityJsSourceSettingIndex`（默认 `'0'`）、194 `aiJsSourceKeysSettingIndex`（默认 `'[]'`）按 AI 段末尾预留位转正；同步 `settings_layout_map.dart`（AI 段 active 33→35、reserved 7→5、预留起 193→195）、`settings_layout_map_test.dart` 与 `docs/架构/settings.md` 登记表（不进导入白名单，仍由导入白名单保护）。
  - 新 `foundation/ai/ai_js_sources.dart`：IsAiJsSourceKey / jsKeyOfAiJsSource / load·save 已选集合（193+194）/ 可用集合（已安装且启用）/ 最终集合（开关开 ∧ 已选 ∩ 可用，按源名/key 排序）。`ai_sources.dart` 的 `normalizeAiSource` 先处理内置别名/小写，再**原样保留大小写**接受合法 JS 源 key；`isSupportedAiSource` = 内置 6 源 ∨ 合法 JS key。
  - `ai_conversation.dart`：新增 `orderedAiSourceKeys()` = 内置 6 源原序 + `aiActiveJsSourceKeys()`；`_visibleAiSourceKeys`、`constrainAiToolSchemasBySources`（新增可选 `activeJsSourceKeys` 供纯逻辑测试注入）、`disallowedSearchSourceResult`、`effectiveAllowedSearchSources`、`scopeTagNames`、`turn_context.online_sources` 全部改用动态顺序。`download_comic` 的 enum 仍按既有「静态 6 源是 orderedAllowed 超集才收窄」规则处理——JS 源在下一轮下载工具支持前不会被写进它的 enum。
  - 设置页：能力开关区加 `JS 自定源` 开关（`ai-js-source-switch`）；开启时缩进二级项 `选择 JS 源（已选/可用）`（`ai-js-source-picker`）→ 底部 `DraggableScrollableSheet` 面板（参考 `showLocalFolderCopySheet` 视觉），源选项用 `OptionChip`（在线搜索页同款，`label = ComicSource.name`、`tooltip = sourceKey`、`key = ValueKey(('ai-js-source', sourceKey))`），带全选/清空/确定（N）；无可用源时二级项禁用并说明；关掉开关只收起二级项、194 选择保留。
  - `#搜绅士` → `custom_js_wnacg` 追加到 `aiPromptSourceTagToSource` 末尾；可见性沿用 `isListed`（非内置恒 true）。
  - `ai_conversation_store._serializeAllowedSources`：内置 6 源按原顺序在前，其余合法 JS key 按 key 排序追加，保证长期来源限制不丢 `#搜绅士`。
- **验收**：`dart analyze lib` 0；新增 `test/ai_js_sources_test.dart`（身份/大小写/读写/可用与最终集合/动态 schema/#搜绅士/长期来源序列化）；新增 AI 设置页 UI 测试（开关、二级项、面板多选、全选/清空、保存 194、关开关保留选择、无可用源禁用）；回归相关 `ai_*` 与 `settings_layout_map_test`。

### 127.4.1 落地结果（2026-12-27）

**实际改动文件**：

| 文件 | 改动 |
|---|---|
| `lib/base.dart` | 仅 193=`'0'`、194=`'[]'` 两槽默认值 + 注释 |
| `lib/foundation/ai/ai_settings.dart` | 新增 `aiCapabilityJsSourceSettingIndex = 193`、`aiJsSourceKeysSettingIndex = 194` |
| `lib/foundation/ai/ai_js_sources.dart`（新） | `isAiJsSourceKey` / `jsKeyOfAiJsSource` / `isAiJsSourceCapabilityEnabled` / `loadAiSelectedJsSourceKeys` / `saveAiSelectedJsSourceKeys` / `aiAvailableJsSourceKeys` / `aiActiveJsSourceKeys` |
| `lib/foundation/ai/ai_sources.dart` | `isSupportedAiSource` = 内置 6 源 ∨ 合法 JS key；`normalizeAiSource` 先小写处理内置/别名，JS 源 trim 后**原样大小写** |
| `lib/foundation/ai/ai_conversation.dart` | 新增 `orderedAiSourceKeys({activeJsSourceKeys})`；`_visibleAiSourceKeys`、`constrainAiToolSchemasBySources`、`disallowedSearchSourceResult`、`effectiveAllowedSearchSources`、`scopeTagNames`、`turn_context.online_sources` 改动态顺序；`send()` 的来源滤除谓词 = 内置看 `isSourceListed` / JS 看 active（未激活 JS 标签按「未识别」，不写有效/长期限制） |
| `lib/foundation/ai/ai_prompt_tags.dart` | 映射末尾加 `'搜绅士': 'custom_js_wnacg'` |
| `lib/foundation/ai/ai_conversation_store.dart` | `_serializeAllowedSources`：内置 6 源原序 + 其余合法 key（JS）按 key 排序追加（修复长期来源限制丢掉 JS 源） |
| `lib/pages/settings/ai_settings_page.dart` + `settings_page.dart`（import） | `JS 自定源` 开关（`ai-js-source-switch`）+ `选择 JS 源（已选/可用）`（`ai-js-source-picker`）+ `DraggableScrollableSheet`（`ai-js-source-sheet`）+ `OptionChip`（`ValueKey(('ai-js-source', sourceKey))`）+ 全选/清空/确定（`ai-js-source-select-all` / `ai-js-source-clear` / `ai-js-source-confirm`） |
| `lib/foundation/settings_layout_map.dart` + `test/settings_layout_map_test.dart` + `docs/架构/settings.md` | 193/194 转正：AI 段 35 活 + 5 预留、全表 98 活 + 33 预留 = 131、预留起 195；两槽登记进在用槽（无旧索引来源、不进导入白名单） |
| `test/ai_js_sources_test.dart`（新） | 30 项：身份/大小写/194 容错与落盘/可用与最终集合/schema 动态化/dispatch 白名单/发送链路与 `turn_context`/未激活 `#搜绅士` 回退/`#搜绅士` 映射与可见性/长期序列化 |
| `test/ai_js_source_settings_test.dart`（新） | 5 项：默认关不展开、开启显示计数；面板 chip 显示名、多选/全选/清空/确定→保存 194 排序落盘+计数刷新；关开关保留 194；无可用源禁用不弹面板；不可用旧勾选保留/提示/清空 |

**UI 决策**：面板按用户 15:14 补充改用 `OptionChip`（在线搜索页同款），不再用 CheckboxListTile——`label = ComicSource.name`（显示名）、`tooltip = sourceKey`（长按可看 key）；底部有「已选 N / 可用 M」说明与「确定（N）」，N=当前可用命中的勾选数。194 里为当前不可用源（停用/卸载）保留的旧勾选不显示成 chip、不计入 N，面板底部提示「另有 K 个已选源当前不可用（保留记录）」；「全选」只补齐可用源，确定后旧记录保留；「清空」连旧记录一起清。空选也可确定（= 暂不给 AI 用 JS 源）。

**验证（实测）**：
- `dart analyze lib`：0 issues；新增测试文件单独 analyze 0。
- 新测：`test/ai_js_sources_test.dart` 30 项全过；`test/ai_js_source_settings_test.dart` 5 项全过。
- 布局：`test/settings_layout_map_test.dart` 通过；`settings_layout_*` / `settings_commit*` / `settings_cold_start_seed` / `r18_source_visibility_*` / `source_repository_test` / `user_data_transfer_test` 共 462 项全过。
- AI 回归：`ai_auto_download_test`、`ai_conversation_prompt_test`、`ai_conversation_test`、`ai_conversation_store_test`、`ai_prompt_tags_test`、`ai_prompt_tags_migration_06_test`、`ai_detail_unified_migration_test`、`ai_comic_detail_json_test`、`ai_download_queue_test`、`ai_result_item_test`、`ai_cover_owners_test`、`ai_chinese_reasoning_settings_test`、`ai_tool_run_fold_setting_test`、`ai_chat_generation_workflow_test` 全过。
- **既有失败（非本轮引入，已用 HEAD 基线对比确认）**：`ai_conversation_cache_prefix_test` 1 项（`#搜jm` 在 R18 默认关闭下被滤成 `online_sources=[]`）；`ai_turn_output_test` / `ai_chat_result_list_widget_test` / `ai_conversation_steering_workflow_test` / `ai_local_library_query_test` / `ai_tool_plugin_integration_test` 5 文件 19 项（多为 `display_result_list` 的 `jm` 被 R18 隐藏源拦截或 `online_sources=['picacg']` 期望；把本次 lib 改动全部还原到 HEAD 后同样 `+38 -19`）。本轮未改这些既有测试。

**遗留 / 下一轮**：
- 搜索/详情/下载工具的 JS 分支、`AiDownloadQueue`、`aiComicDetailJson` 与展示层 6 源 switch（计划 C/D/E/F 其余部分）仍未做；因此本轮开启开关并勾选后，`search_online` 的 enum 里会出现 JS 源，但该工具 execute 仍会回 `unsupported source`（下一轮补 JS 分支）。`download_comic` 的 enum 本轮刻意仍只保留静态 6 源（`constrain` 在 orderedAllowed 非静态子集时不收窄），不会把 JS 源写进去。
- `ai_conversation_store._serializeAllowedSources` 本轮已修（不再丢 JS 源）；但 `docs/架构/00-总览.md` 的 123/125 摘要仍写「JS 仍不支持」（对详情/下载工具仍属实），待下一轮工具接入后统一回写。
- 已知边界（既有，未在本轮改）：`ComicSourceSettings.isEnabled` 对 key 做 `toLowerCase()` 查询，而 `ComicSourcePreferences.setEnabled` 以 `source.key` 原样写入；若某 JS 源 key 含大写，停用状态可能查不到。`aiAvailableJsSourceKeys` 沿用 `ComicSource.availableSources`（`source.isEnabled`），若真遇到大写 key 的停用问题需在 `comic_source_settings` 侧统一修。
- `#搜绅士` 在绅士源未激活时：发送时按「未识别」滤掉（不写有效/长期限制，turn_context 无来源），气泡仍回显 `#搜绅士`；有效来源回退到既有长期限制或全部可见来源（与 R18 隐藏标签同口径），**不会**真的搜到绅士源，也不会硬报「源不可用」。若产品希望此时直接提示「请先开启/勾选绅士源」，需另做硬拦截（本轮未做）。
- 真机 UI 未验证（本轮只跑自动化；面板滚动手势、长按 tooltip 在真机的手感待验）。

---

## 127.5 执行记录：搜索与详情（阶段 B，2026-12-27）

- **`search_online_tool.dart`**
  - schema：`parametersSchema` 改动态 getter —— `source.enum` = 内置 6 源 + `aiActiveJsSourceKeys()`；description 动态写「当前启用：…」（无限制时模型也能看到 JS 源）。
  - `_executeJsSearch`：`ComicSource.find(key)` → null → `unsupported source`；`!isEnabled` → 「JS 源已停用…」；**active 闸门**（`aiActiveJsSourceKeys().contains`，未激活 → `unsupported source`）；`searchPageData == null` → 「该来源不支持搜索」；`requiresLogin && !isLoggedIn` → 登录提示；`SearchQuery(keyword, option: data.defaultOption, effectiveKeyword: keyword)`（`jsOptions` 留空 → 源默认）→ `data.openSession(query)(page)` → `{source, page, maxPage?(subData is int), items: _baseComicJson(...), note}`。
  - 内置 6 源分支/返回形状未改。
- **`get_comic_detail_tool.dart`**
  - JS 源：不套内置 id 正则；`normalizeAiDetailId` 对 JS 走 `JsComicIdentity.comicIdFor`（同源 `js:custom_js_<key>:<id>` 包装剥回裸 id；串源/残缺/控制字符 → 空 → 「作品标识无效或缺失」）；`isEnabled` + active 闸门；统一入口把 target 规范成 `js:custom_js_<key>:<id>`。
  - `ai_comic_detail_json.dart`：`aiComicDetailJson` 的 `default` 分支出 JS 分支 `_jsComicDetailJson`（`source/id/title/subTitle/author/uploader/coverUrl/tags/description/pageCount/chapterCount/chapters[{id,name,group?}]/updateTime/publishTime/stars/likeCount/commentCount`）；未知非 JS 源仍 throw StateError。`normalizeAiDetailId` 加 JS 分支。
  - `include_cover`：`ai_cover_loader.dart` 增 `AiCoverRequest.fromJsDetail(source, JsComicDetail)`（异步取 `comic.onImageLoad` headers 后走原 `loadAiCover` 安全链路）+ `AiCoverScope.capture` 放行 JS 源；取头失败退回空头不阻断文本。
- **未激活 JS 的硬拦截**：`search_online` / `get_comic_detail` 工具层 + `ai_conversation.disallowedUnlistedSourceResult`（JS 未激活 → 新文案「该 JS 来源未对 AI 启用，请先在 AI 设置 →「JS 源」开启并勾选对应源」；JS 源不看 R18 列） + `display_result_list` 条目同样处理。
- **测试**：新 `test/ai_js_tools_test.dart`（9 条：搜索 JS/失败/停用/schema enum、详情 JS/归一/未激活、下载 schema/未激活）；`test/ai_comic_detail_json_test.dart` 旧契约更新（JS → JS 形状、未知源仍 throw）；`test/ai_download_js_test.dart` 18 条、`test/ai_result_js_open_test.dart` 等（阶段 C 子代理所写）全过。
- **回归**：`ai_comic_detail_json_test`、`ai_detail_unified_migration_test`、`ai_download_queue_test`、`ai_auto_download_test`、`ai_conversation_prompt_test`、`ai_download_list_page_test`、`ai_js_sources_test`、`ai_js_source_settings_test`、`settings_layout_map_test`、`ai_js_tools_test` 合跑 **149 过**。全 `ai_*.dart` 48 文件 631 条：611 过 / 20 失败，**20 条在 73c76b2 基线 worktree 复现为同样失败（既有）**。

## 127.6 执行记录：下载与展示（阶段 C，2026-12-27）

- **`download_comic_tool.dart`**：schema enum 动态（6 内置 + active JS）；白名单 = 内置 6 ∨（JS ∧ active）；`raw is JsComicDetail` 分支 `_enqueueJsComic`：`acquireJsRuntime(jsKey)` → `enqueueJsSource(runtime, detail)`；taskId `jsDownloadId(source, detail.id)`，title `detail.title`。
- **`ai_download_queue.dart`**：`startDownloadWithReason` 白名单同上 + JS 分支 `_enqueueJsSource`（同 runtime 获取；失败原因转 `Res.error`）。
- **`ai_conversation.dart`**：`constrainAiToolSchemasBySources` 移除 `download_comic`「静态 enum 超集才收窄」守卫（下载已支持 JS，统一按 `orderedAllowed` 含 JS 收窄）。
- **展示层**：`display_result_list_tool` 源 enum 动态；`ai_result_item.dart` 增 `aiResultSourceLabel`（JS → `ComicSource.find(key)?.name`，未注册回落 key）与 `aiResultItemToComic`；`ai_chat_page` / `ai_item_list_page` / `ai_download_list_page` 的 6 源 switch 改走通用来源名（JS 源显示「绅士漫画」等）。
- **测试**：`test/ai_download_js_test.dart`、`test/ai_result_js_open_test.dart`（子代理已写，18 过）；`ai_download_list_page_test` / `ai_js_sources_test` 更新。

### 127.6.1 落地结果（2026-12-27）

**实际改动文件**：

| 文件 | 改动 |
|---|---|
| `lib/foundation/ai/tools/download_comic_tool.dart` | 动态 schema（内置 6 源 + `...aiActiveJsSourceKeys()`，description 提 JS 源）；白名单 = 内置 6 源 ∨（`jsKeyOfAiJsSource != null` ∧ `aiActiveJsSourceKeys().contains(source)`），未激活仍回 `unsupported source`；`raw is JsComicDetail` → `_enqueueJsComic`：`acquireJsRuntime(jsKey)`（取不到 → `jsRuntimeFailureMessage` 经 `Res.error` 透传）→ `OnlineDownloadManager.instance.enqueueJsSource(runtime, detail)`（默认全部章节）；`taskId = OnlineDownloadManager.jsDownloadId(source, detail.id)`、`title = detail.title` |
| `lib/foundation/ai/ai_download_queue.dart` | `startDownloadWithReason` 白名单同上（未激活 JS → 保持旧文案 `不支持的来源: <source>`）；`raw is JsComicDetail` → `_enqueueJsSource(jsKey, raw)`（同 `acquireJsRuntime` → `enqueueJsSource`）；失败仍保留队列条目并返回可展示原因；`startAll` 经同一方法自动覆盖 JS；`addItems` 的 `isSupportedAiSource` 已在基础层放行 JS 形态，未改 |
| `lib/foundation/ai/ai_conversation.dart` | 仅 `constrainAiToolSchemasBySources`：删掉 `download_comic`「静态 6 源 enum 是 orderedAllowed 超集才收窄」守卫；现在与 search/detail 同一路径按 `orderedAllowed`（内置 6 源 + active JS）收窄；`allowedSources == null` 仍原样返回；`_getEnabledToolSchemas` 注释同步 |
| `lib/foundation/ai/tools/display_result_list_tool.dart` | `parametersSchema` 改动态：`items.items.properties.source.enum` = 内置 6 源 + active JS；items/source 的 description 提 JS 源；`execute` 未改（`AiResultItem.decodeToolData` → `normalizeAiSource` 已接受 JS） |
| `lib/foundation/ai/ai_result_item.dart` | 新增 `aiResultSourceLabel(source)`（仅 JS → `ComicSource.find(trim)?.name`，未注册/已卸载回落 key；内置源保持原 key）与 `aiResultItemToComic(item)`（结果条目 → `CustomComic`，供 JS 详情页消费） |
| `lib/pages/ai/ai_chat_page.dart` | `_CompactResultCardRow._openDetail` 的 `default`：JS 源 → `ComicSource.jsComicPageBuilderFor(jsKey)(aiResultItemToComic(item))`（不再 `_openList`）；`_DownloadConfirmCard` 来源行用 `aiResultSourceLabel` |
| `lib/pages/ai/ai_item_list_page.dart` | `_openDetail` 的 `default`：JS 源 → 同上 JS 详情页（不再 `_showFallbackSheet`）；`DownloadedComicTile.type` 改传 `aiResultSourceLabel(item.source)`（JS 源卡片角标显示「绅士漫画」） |
| `lib/pages/ai/ai_download_list_page.dart` | `_sourceBadge` 文案改 `aiResultSourceLabel`（JS 源显示源名，内置源保持原 key） |
| `lib/foundation/ai/ai_conversation_store.dart` | 未改：`_serializeAllowedSources` 已在 127.4 改为「内置 6 源原序 + 其余合法 JS key 排序追加」，长期来源限制不丢 JS 源 |

**测试（实测）**：

- 新 `test/ai_download_js_test.dart`（16 项）：
  - `download_comic`：schema enum（6 源 + active JS；开关关 / 未勾选 / 停用不带 JS）；未激活 → `unsupported source` 不取数；active → 统一取数（canonical target `js:custom_js_jstest:work-7`）→ 取运行时 → `enqueueJsSource`（taskId = `jsDownloadId`、title、2 章全入队）；raw 缺失 / 错型 →「详情数据异常…」；取数失败透传；引擎已释放 → 透传入队原因；真实 schema 经 `constrain` 收窄含 JS。
  - `AiDownloadQueue`：`addItems` 放行 JS；未激活 → `不支持的来源: …` 不取数；active → 入队并移除条目；`startAll` 含 active JS（走默认分派 + 假 JS 宿主 `comic.loadInfo`）；入队被拒保留条目。
  - `display_result_list` schema enum + 执行保留 JS sourceKey；`aiResultSourceLabel` / `aiResultItemToComic`。
- 新 `test/ai_result_js_open_test.dart`（2 项 widget）：`AiResultListEntryCard` 点 JS 条目 → 进入 JS 详情入口（未装载时显示带原因错误页），不回落清单页；`AiItemListPage` 点 JS 条目前断言卡片角标显示「绅士漫画」、不显示 `custom_js_jstest`，点击 → 同上，不落占位 sheet。
- `test/ai_js_sources_test.dart`（30 项）：`download_comic` constrain 用例改为期望含 active JS（`['jm', 'custom_js_wnacg']`）并断言原 schema 不受污染；其余 29 项不变。
- `test/ai_download_list_page_test.dart`（6 项）：新增「JS 条目来源标显示「绅士漫画」、不显示 `custom_js_wnacg`」；原 5 项反馈用例不变。
- **静态**：`dart analyze lib/foundation/ai lib/pages/ai test/ai_download_js_test.dart test/ai_result_js_open_test.dart test/ai_download_list_page_test.dart test/ai_js_sources_test.dart` → 0 issues。
- **回归（本轮实测）**：
  - 核心 8 文件 121 项全过：`ai_auto_download_test`、`ai_download_queue_test`、`ai_conversation_prompt_test`、`ai_js_sources_test`、`ai_detail_unified_migration_test`、`ai_result_item_test`、`ai_result_js_open_test`、`ai_download_js_test`。
  - 扩展 10 文件 160 项全过：`ai_conversation_test`、`ai_conversation_store_test`、`ai_result_cover_test`、`ai_cover_owners_test`、`ai_cover_loader_test`、`ai_detail_cover_workflow_test`、`ai_chat_generation_workflow_test`、`ai_detail_text_compatibility_test`、`ai_comic_detail_json_test`、`ai_js_tools_test`。
  - 基线既有失败 6 文件 42 过 / 20 失败：与 127.4 记录一致（`ai_turn_output_test` 12、`ai_chat_result_list_widget_test` 1、`ai_conversation_steering_workflow_test` 4、`ai_local_library_query_test` 1、`ai_tool_plugin_integration_test` 1、`ai_conversation_cache_prefix_test` 1；多为 R18 默认关闭下 `jm` 被隐藏源拦截，`ai_local_library_query_test` 本机另有 Windows 临时目录删除占用）。本阶段未改这些测试、未引入新失败。

**已知边界 / 遗留**：

- 未跑真机、构建、`flutter run`（本阶段只做自动化；全链路真机联调见 `交接待办.md` 第 172 条）。JS 入队测试用假 `JsEngineHost` + 真实 `OnlineDownloadManager.instance`（暂停态），真实 JS 引擎下的 `comic.loadEp` 取图 / 下载完成链路未在本阶段实测。
- JS 源在入队后被关掉能力开关 / 取消勾选 / 停用 / 卸载：队列残留条目按 `不支持的来源: <source>` 失败并保留（沿用旧文案与 `ai_download_queue_test` 既有契约），不会误入队；如需更具体的引导文案（如「请重新勾选」）可后续在队列层细化。
- AI 结果打开 JS 详情页由 `ComicSource.jsComicPageBuilderFor(jsKey)` 承接；源未安装 / 引擎失败时由该入口的带原因错误页承担（`acquireJsRuntime` 归因），本阶段未新增其它入口。
- `ai_conversation.dart` 同文件中阶段 B（127B）另改了 `disallowedUnlistedSourceResult`（JS 未激活的 dispatch 硬拦截与文案），不属于阶段 C；两处并存：dispatch 层先给「该 JS 来源未对 AI 启用…」，工具层直接调用时仍回 `unsupported source` / `不支持的来源: …`。

## 127.7 真机记录（2026-12-27 17:20–17:21，用户反馈）

- 用户真机（K30 系列）：AI 设置开「JS 源」+ 勾选绅士源（`custom_js_wnacg`）→ 让 AI 用 JS 绅士源搜索。
- `search_online · custom_js_wnacg` 成功（查看 24 条原始结果）→ `display_result_list` 成功（查看 2 条原始结果）→ 2 张结果卡正常显示 → `download_comic · 已加入下载队列` 成功 → `get_download_status` 显示任务 `js_643989…`（wnacg 378230）「已入队，目前下载中（0%）」。
- 用户反馈：「搜索可以、下载也试了正常」。
- 备注：该截图**未出现 `get_comic_detail` 直接调用**；但 `download_comic` 内部走 `fetchOnlineComicDetail`（JS 分支 → `runtime.detail` → `JsComicDetail`），取详情链路已通。
- 仍待验：`get_comic_detail` 直接调用 + `include_cover` 视觉封面、`#搜绅士` 标签、未激活 JS 源硬拦截、R18 关闭仍可选、下载完成落库 / 队列失败续跑。
