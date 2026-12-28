状态: 部分完成
类型: 计划
涵盖: AI 下载工具（`download_comic`）与 AI 待下载队列（`AiDownloadQueue`）从 4 源扩到 6 源（+ pixiv、komiic）；R18 可见性只过滤 R18 源、不再把 `download_comic` 整体从模型工具表移除；队列下载失败时的界面反馈。
创建时间: 2026-12-26 16:55
最后修改时间: 2026-12-26 18:15
来源/作者: 写计划 AI（主代理，依据用户 2026-12-26 真机反馈）；G2 修订：主代理（按 g2-review-125 的 M1–M4 + should-fix）
关联计划: [123 · AI 接入统一详情](123-计划-AI接入统一详情.md)（123 §1 明写「不扩 download_comic 的 4 源限制」；本计划推翻该限制）、[40 · R18 内置源可见性开关](40-计划-R18内置源可见性开关.md)（`download_comic` 只服务 4 R18 源的旧口径）
对应待办: [交接待办](../../../交接待办.md) 157 条（其中 `:1072`「pixiv/komiic → unsupported source」一条将被本计划改变）

> G2 修订摘要（2026-12-26，`g2-review-125`）：
> - M1 测试清单改为 G2 核实的完整必改清单（含 `ai_auto_download_test.dart:249-265` 那条必红断言）；
> - M2 taskId 公式写死：pixiv `'pixiv${raw.id}'`、komiic `'komiic${raw.id}'`、title `raw.title`（`enqueuePixiv` 不返回 taskId）；
> - M3 失败提示要可测 + `_startAll` 同症状一并处理 + 新增页面测试；
> - M4 文档更新指向 `00-总览.md:166`（`ai-and-nav.md` / `01-设计意图手册.md` 无此句）。
> - should-fix 已吸收：`effectiveAllowedSearchSources` 已与 visible 取交集、`disallowedUnlistedSourceResult` 已覆盖 `download_comic`、allowedSources 对 `download_comic` 不硬拦是既有缺口（本计划不新增）、升级路径验收、prompt 测试新期望具体化、SnackBar 实现细节。

# 125 · AI 下载支持 pixiv / komiic

## 0. 问题 / 方案 / 验收（三行）

- **问题**：2026-12-26 用户真机反馈——AI 说「可加入下载队列的源只有 picacg、jm、ehentai 和 nhentai，pixiv 不在其中」。pixiv / komiic 是非 R18 源、始终可见，但 `download_comic` 仍被 4 源白名单挡住；且 R18 关闭时 `download_comic` 会被整个从工具表移除（因为它只服务 R18 源——这个耦合本身写错了）。底层 `enqueuePixiv` / `enqueueKomiic` 早已存在，卡点只在 AI 层。
- **方案**：`aiDownloadableSources` 由 4 源扩到 6 源；`download_comic` schema enum 同步 6 源；`download_comic.execute` 与 `AiDownloadQueue.startDownload` 的入队 switch 加 pixiv / komiic 分支；`_getEnabledToolSchemas` 不再因 R18 关闭移除 `download_comic`（改由 `constrainAiToolSchemasBySources` 按「可见源」把 enum 收窄到实际可见的源——R18 关闭时只剩 pixiv / komiic）。
- **验收**：R18 开：`download_comic` 的 enum 为 6 源，pixiv/komiic 可成功入队；R18 关：`download_comic` 仍对模型暴露且 enum 只有 pixiv/komiic，传 R18 源被隐藏源拦截；`AiDownloadQueue.startDownload` 对 pixiv/komiic 成功；队列下载失败有可见反馈；相关测试更新并通过、analyze 干净。

## 1. 背景与用户意图

用户 2026-12-26 发来旧版本截图（AI 回复「这两张目前无法下载：可加入下载队列的源只有 picacg、jm、ehentai 和 nhentai，pixiv 不在其中」），问「现在有相关的解决了吗」。调研确认：**当前 HEAD `a252987` 仍未支持**。用户补充：「就算 R18 开关不开，pixiv、komiic 不也在那之外吗」——指出 R18 开关只该隐藏 4 个内置 R18 源，pixiv/komiic 始终可见、理应可下载。

**结论**：本计划要做的三件事（按用户意图）：
1. AI 下载支持 **pixiv 与 komiic**（六源全支持）；
2. **R18 关闭时 `download_comic` 仍可用**（只对 pixiv/komiic；不再整体隐藏）；
3. 队列下载失败要有**可见反馈**（现在点了没反应）。

## 2. 事实基线（2026-12-26，HEAD a252987）

| 位置 | 现状 |
|---|---|
| `lib/foundation/ai/ai_comic_detail_json.dart:17-27` | `aiDownloadableSources` = `{picacg, jm, ehentai, nhentai}`（4 源）；注释明写「pixiv / komiic 只能只读查询详情，不进入 AI 下载队列」。 |
| `lib/foundation/ai/tools/download_comic_tool.dart:32-42` | `parametersSchema.source.enum` 只有 4 源——旧截图里 AI 说「只有四个」就是从这来的（模型读 enum 后转述）。 |
| 同文件 `:50-54` | `execute` 先 `if (!aiDownloadableSources.contains(source)) return failure('unsupported source')`。 |
| 同文件 `:68-96` | 入队 switch 只有 Picacg/Jm/Eh/Nh 四分支（`enqueuePicacg/enqueueJm/enqueueEhentai/enqueueNhentai`）。 |
| `lib/foundation/ai/ai_download_queue.dart:69-73` | `startDownload` 同样检查 `aiDownloadableSources`，不通过记 `不支持的来源: $source` 日志、返回 false。 |
| 同文件 `:86-96` | 入队 switch 同样只有 4 源。 |
| `lib/foundation/ai/ai_conversation.dart:2649-2674` | `_getEnabledToolSchemas`：`visibleSources = _visibleAiSourceKeys()`（按 `ComicSourceSettings.isSourceListed`）；`r18OutputVisible = _hasVisibleR18OutputSource(visibleSources)`；**`if (!r18OutputVisible && (toolName == 'download_comic' || toolName == 'search_by_image')) return false;`（`:2661-2664`）** —— R18 关闭时整个工具被移除。 |
| `lib/foundation/ai/ai_conversation.dart:330-341` | `_visibleAiSourceKeys()` 按 `isSourceListed`（R18 关闭时 4 个 R18 源隐藏；pixiv/komiic 始终可见）。 |
| `lib/foundation/ai/ai_conversation.dart:420-453` | `constrainAiToolSchemasBySources`：对 `download_comic` 先判断「静态 enum 是否包含全部 `orderedAllowed`」，是则把 enum 设为 `orderedAllowed`；否则原样返回（不收窄）。**只要静态 enum 扩到 6 源，收窄逻辑即可自动工作**（R18 关 → orderedAllowed={pixiv,komiic} ⊂ 6 源 → 收窄为该 2 源）。 |
| `lib/foundation/online_download_manager.dart:1874-1900` | `enqueuePixiv(PixivComicInfo)` 已存在（`enqueuePixivForBatch` 也在）。 |
| 同文件 `:1957` | `enqueueKomiic(KomiicComicInfo)` 已存在。 |
| `lib/foundation/ai/ai_sources.dart:1-18` | 6 源集合 `aiSources` + `normalizeAiSource`（含 pixiv/komiic 归一）。 |
| `lib/foundation/ai/ai_download_queue.dart:186-197` | `addItems` 用 `isSupportedAiSource`（6 源）→ **pixiv/komiic 现在可以进 AI 待下载队列**；但点下载会在 `startDownload` 被白名单拒绝。 |
| `lib/pages/ai/ai_download_list_page.dart:356-359`（约） | 下载按钮 `onPressed: () => _startDownload(item)` **不处理返回值、无 SnackBar**（全文件无 SnackBar）→ 失败时「点了没反应」。 |
| `lib/pages/ai/ai_item_list_page.dart:273-297` | AI 结果清单多选「加入下载队列」走 `AiDownloadQueue.addItems`（6 源放行）。 |
| `lib/pages/ai/…` pixiv 详情页 | 结果清单点 pixiv 条目 → `PixivComicPageV2` → `onDownload` 走 `downloadPixivToFolder`，手动下载可用（现行绕行）。 |
| `lib/foundation/ai/ai_conversation.dart:485-510`（`disallowedUnlistedSourceResult` 等） | 隐藏源拦截：R18 关闭时若模型传入隐藏源会被本地拒绝——放宽 `download_comic` 暴露后，这条应继续拦住 R18 源（`visibleSources` 已排除它们）。 |
| `lib/foundation/ai/tools/display_result_list_tool.dart:26` | 文案仍写「来源：picacg/jm/ehentai/nhentai」但 enum 已 6 源 —— **文案与实际不一致**（顺带修）。 |

### 锁定 4 源的既有测试（本计划会改它们）

**必改（G2 已核实的完整清单，别再「执行时全量确认」）**

- `test/ai_comic_detail_json_test.dart:762-769`：断言 `aiDownloadableSources == {picacg,jm,ehentai,nhentai}` → 改 **6 源集合**；仍断言 `contains('custom_js_foo')` 为 false（JS 不支持不变）。
- `test/ai_detail_unified_migration_test.dart:609-616`：`download_comic` 对 pixiv/komiic → 原 `unsupported source` → 改**可成功入队**（用 fake `detailFetcher` 返回 raw）；JS/未知仍 `unsupported source`。
- 同文件 `:703-721`：`AiDownloadQueue.addItems([pixiv, komiic])` → 原 `startDownload` false → 改 **true、条目移除**。
- `test/ai_conversation_prompt_test.dart:258-320`：`download_comic` 的 enum 4 源 → 6 源。**具体期望**：该测试传入 `{'picacg','pixiv','komiic'}`（`:280`）→ 收窄后 enum 应为 `['picacg','pixiv','komiic']`（按 `_orderedAiSources` 顺序，**不是 6 源全集**）；`:304-311` 的 `{'jm','picacg'}` 子集仍为 `['picacg','jm']` 不用改。
- 同文件 `:407-458`：R18 关闭时 `_getEnabledToolSchemas` 不暴露 `download_comic` → 改**仍包含**，且 enum 仅 `[pixiv, komiic]`；`search_by_image` 仍不暴露。
- **`test/ai_auto_download_test.dart:249-265`**：独立测试「R18 内置源默认关闭时 download_comic 不暴露给模型」`expect(toolNames, isNot(contains('download_comic')))` → **必红**；改为「R18 关时仍含 `download_comic`，enum 仅 `[pixiv,komiic]`」，并保留 `downloader.calls` 为空断言。另 `:61-64` 注释同步（「只服务四个内置 R18 源」）。
- 新期望的具体 enum 值见上；不要只写「4→6」。

**不需要改（G2 已确认，不依赖真实 schema/R18 过滤）**：`ai_local_library_query_test.dart:55`（直接读未过滤 registry）、`ai_conversation_steering_workflow_test.dart:514-555`（假 `_MutationTool`）、`ai_conversation_test.dart`（假 toolCall）、`ai_detail_cover_workflow_test.dart`（fixture）、`ai_turn_output_test.dart`（fixture）、`ai_conversation_prompt_test.dart:212-233`（深复制测试）。

## 3. 执行范围

### P0 · 放开 6 源
1. `ai_comic_detail_json.dart`：`aiDownloadableSources` 加 `aiSourcePixiv`、`aiSourceKomiic`；更新上方注释（123 的「4 源限制」被本计划推翻；JS 源仍不支持）。
2. `download_comic_tool.dart`：
   - schema enum 加 `aiSourcePixiv, aiSourceKomiic`；
   - `execute` switch 加 pixiv / komiic 分支：从 `result.rawDetail` 取 `PixivComicInfo` / `KomiicComicInfo` → `OnlineDownloadManager.instance.enqueuePixiv(raw)` / `enqueueKomiic(raw)`；
   - **`taskId` / `title` 写死（G2 已核对）**：`enqueuePixiv` / `enqueueKomiic` 返回的是 `Res<bool>`、**不返回 taskId**；taskId 在 `OnlineDownloadTask.taskId`（`online_download_manager.dart:285-291`）——pixiv → **`'pixiv${raw.id}'`**、komiic → **`'komiic${raw.id}'`**、`title: raw.title`。执行时 import `pixiv_models.dart` / `komiic_models.dart`，分支写 `aiSourcePixiv when raw is PixivComicInfo` / `aiSourceKomiic when raw is KomiicComicInfo`。失败走 `AiToolResult.failure(enqueue.errorMessageWithoutNull)`。
   - 注释更新（去掉「保持 4 源限制」的说法）。
3. `ai_download_queue.dart`：`startDownload` 的 switch 同样加 pixiv / komiic 分支。
4. **R18 可见性解耦**（`ai_conversation.dart:2661-2664`）：
   - 改：`if (!r18OutputVisible && toolName == 'search_by_image') return false;` —— 只保留 `search_by_image`（其结果固定来自 R18 源）。
   - `download_comic` 不再因 `!r18OutputVisible` 被移除；其 enum 由 `constrainAiToolSchemasBySources(enabledSchemas, effectiveSources)` 收窄（R18 关 → `visibleSources` = {pixiv, komiic} → enum 只剩这 2 个；R18 开 → 6 源）。
   - **已核实（G2，无需再「确认」）**：`effectiveAllowedSearchSources`（`ai_conversation.dart:766-783`）**已与 `_visibleAiSourceKeys()` 求交集**，交集空则回退 null；`_getEnabledToolSchemas` `:2672` 的 `effectiveSources = effectiveAllowedSearchSources ?? visibleSources` 因此不会把 R18 源放进 enum（R18 关 + 历史 `#搜jm` 也只会得到 `{pixiv,komiic}`）。`constrainAiToolSchemasBySources` 的 download_comic 特判（`:439-447`）在静态 enum 扩到 6 源后：`orderedAllowed={pixiv,komiic}` 是子集 → enum 设为 `[pixiv,komiic]`；R18 开 + 无约束 → 6 源。**不需改这两处收窄逻辑**。
   - **隐藏源拦截已覆盖（G2）**：`disallowedUnlistedSourceResult` 已覆盖 `download_comic`（`ai_conversation.dart:500-503`），调用点三处：`:2096-2102`（自动下载关分支先拦）、`:2122`（blockedResult）、`:2555`（确认后 dispatch 前再拦）。**无需补**。
   - **边界（G2 S2）**：`disallowedSearchSourceResult`（`:458-483`）只认 `search_online` / `get_comic_detail`，所以「R18 开 + 会话 `#搜pixiv` 时模型硬传 `download_comic(source:'jm')`」不会被 allowed 源拦（enum 已缩成 `[pixiv]` 但调用不拒）——这是**既有缺口**；**本计划只保证「enum 收窄 + 可见性硬拦」，不新增 allowedSources 对 download_comic 的 dispatch 层硬拦**（要做另开）。
5. **文案**：`display_result_list_tool.dart:26` 的 items 说明「来源：picacg/jm/ehentai/nhentai」改成 6 源，与 `:56` 的 enum 一致。

### P1 · 队列下载失败的可见反馈
6. `ai_download_list_page.dart` 的下载按钮/`_startDownload`（`:158-159`、按钮 `:356-359`）：`startDownload` 返回 false 时给用户可见反馈——**SnackBar**（`ScaffoldMessenger.of(context).showSnackBar`；同目录先例 `ai_item_list_page.dart:286-289`，注意 `mounted` 判空、`_startDownload` 是 State 方法）。成功可保留现状或加「已加入下载队列」。
7. **明确选一种实现（G2 S5）**：`startDownload` 仍返回 `Future<bool>`（不改公共 API 语义）；**新增一个带原因的入口**（如 `Future<({bool ok, String? error})> startDownloadWithReason(...)`，内部复用现有逻辑，`startDownload` 包一层 bool）；页面用带原因版本 → SnackBar 文案「下载失败：<原因>」。失败原因当前只在 `_logStartDownloadError`（`:118-124`）里。
8. **`_startAll` 同症状一并处理（G2 M3）**：`_startAll()`（`:161`）→ `AiDownloadQueue.instance.startAll()`（`:131-142`，void、失败静默）。改 `startAll` 返回统计（如 `({int ok, int failed})`）或逐条拿结果；页面在完成后提示「已开始 N 项，M 项失败」，全成功可不提示或提示「已开始 N 项」。**注意**：`startAll` 遍历 `_items` 全量（含 R18 关闭时页面不展示的 R18 条目）是既有行为（`ai_download_list_page.dart:38-40` 注释），**不要改这个遍历面**。
9. **可测性（G2 M3）**：失败/成功提示要能被 widget 测试断言（`find.byType(SnackBar)` / `find.text`）。现有 `test/` 下没有 `AiDownloadListPage` 的测试 → 新增 `test/ai_download_list_page_test.dart`。**注意：`AiDownloadQueue` 是私有构造单例、页面直接调 `AiDownloadQueue.instance`，不可注入** → 给页面加可选注入参数（默认真实单例，测试传假队列）**或**抽可测反馈函数 + 页面接线断言；也可用公开的 `downloading` 集合预置制造 false。断言 SnackBar 文案出现。

### P2 · 测试与文档
10. 更新上面「必改」清单里的测试为 6 源口径；新增：
   - `download_comic(pixiv, id)` / `(komiic, id)` → 成功入队（fake `detailFetcher` 返回 raw `PixivComicInfo`/`KomiicComicInfo`，断言返回的 `taskId` == `'pixiv${id}'` / `'komiic${id}'`、`title` == raw.title、入队发生）；
   - `AiDownloadQueue.startDownload(pixiv item)` → true、条目移除（**含升级路径 S3**：旧队列里已存在的 pixiv/komiic 条目（`addItems` 6 源放行）升级后应能直接点下载成功）；
   - R18 关闭：`_getEnabledToolSchemas` 仍含 `download_comic`，其 enum == `[pixiv, komiic]`（顺序按 `_orderedAiSources`）；`search_by_image` 仍被移除；
   - R18 关闭 + 模型传 `download_comic(source: 'jm')` → 被隐藏源拦截（不发请求）；
   - R18 开：enum 6 源 `[picacg,jm,ehentai,nhentai,pixiv,komiic]`；
   - P1 的 SnackBar 用例（失败 → 有提示；`_startAll` 部分失败 → 统计提示）。
11. 文档：`docs/架构/00-总览.md:166` 那句 4 源白名单 + 旧 taskId 公式 更新为 6 源；**`docs/架构/ai-and-nav.md` 与 `01-设计意图手册.md` 已核实没有「只读 6 源 / 下载 4 源」的句子，无需改**（G2 M4）。`交接待办.md:1072` ④「download_comic 4 源入队、pixiv/komiic → unsupported source」一句更新（157 条整体保留，别整条删）；123 计划顶部加一行「被 125 取代：下载源限制已扩为 6 源」；本计划回写。
12. 文案：`display_result_list_tool.dart:26` 的「来源：picacg/jm/ehentai/nhentai」→ 6 源（与 `:56` enum 一致；全仓测试无断言该旧文案，G2 S6）。

## 4. 不执行

- **JS 自定义源：本计划不涉及**（用户 2026-12-26 明确说明「后续叫专门处理 JS 源的会话接回 JS 的支持」）。当前 AI 完全未接 JS 源（`normalizeAiSource` 只认 6 个内置源；搜索/详情/下载/展示都不接受 `custom_js_*`），而普通 UI 与 `enqueueJsSource` 已具备 JS 下载能力，缺口在 AI 层（源枚举/动态 schema/JS 详情 JSON 契约/封面语义/`isEnabled` 前置），123 §3.2 P1-B 只写了方案、未排期。**不在本计划里扩 JS**；如后续要做，按 123 P1 另立计划。
- 不支持 JS 自定义源进入 `download_comic`（依赖 JS 源详情下载能力，123 P1 才讨论；本计划不扩）。
- 不改 `search_online` / `get_comic_detail` / `display_result_list` 的源能力（它们已 6 源）。
- 不改 R18 可见性本身（`isSourceListed`、设置项、默认值）。
- 不改 `aiDownloadableSources` 之外的下载管线、详情抓取、网络层。
- 不改 `search_by_image` 的 R18 关闭移除规则。
- 不做真机装机（需用户在场）。

## 5. 关键决策（已按用户 2026-12-26 指示定）

- **D1**：`aiDownloadableSources` 直接扩为 6 源（不另建新集合）。
- **D2**：R18 关闭时 `download_comic` **不再整体移除**，改由可见源收窄 enum（R18 关 → 只剩 pixiv/komiic）。用户原话：「就算 R18 开关不开，pixiv、komiic 不也在那之外吗」。
- **D3**：`search_by_image` 仍按 R18 关闭移除（它只服务 R18 源，不在本计划范围）。
- **D4**：pixiv / komiic 的 `taskId` / `title` 公式照 `enqueuePixiv` / `enqueueKomiic` 既有约定与既有调用方；不新造格式。
- **D5**：JS 源不支持（维持现状）。
- **D6**：队列下载失败给 SnackBar 反馈（P1，顺带修「点了没反应」）。

## 6. 具体执行步骤

1. 读 `download_comic_tool.dart`、`ai_download_queue.dart`、`ai_comic_detail_json.dart`、`ai_conversation.dart`（`_getEnabledToolSchemas` / `constrainAiToolSchemasBySources` / `disallowed*`）、`online_download_manager.dart` 的 `enqueuePixiv`/`enqueueKomiic` 与 `PixivComicInfo`/`KomiicComicInfo` 字段。
2. 改 `aiDownloadableSources` + `download_comic_tool.dart` + `ai_download_queue.dart`（P0 1-3）。
3. 改 `ai_conversation.dart` 的 R18 门控（P0 4），并核实隐藏源拦截仍有效。
4. 文案（P0 5）与 P1 反馈。
5. 更新/新增测试（P2），跑 `flutter test test/ai_*` 相关文件与 `flutter analyze`。
6. 回写本计划 + 架构/待办。

## 7. 验收标准

- **R18 开**：`download_comic` 的 `source.enum` = 6 源 `[picacg,jm,ehentai,nhentai,pixiv,komiic]`；`download_comic(pixiv, 有效 id)` 与 `(komiic, 有效 id)` 成功入队（返回 `taskId` == `'pixiv${id}'` / `'komiic${id}'`、`title` == raw.title、`已加入下载队列`）；`AiDownloadQueue.startDownload` 对 pixiv/komiic 条目成功并移出队列；**升级路径**：旧队列里已存在的 pixiv/komiic 条目（`addItems` 6 源放行）升级后可直接点下载成功。
- **R18 关**：`_getEnabledToolSchemas()` 仍包含 `download_comic`，其 enum 仅 `[pixiv, komiic]`（按 `visibleSources` 收窄）；`search_by_image` 仍被移除；模型传 `download_comic(source:'jm'|'picacg'|'ehentai'|'nhentai')` 被隐藏源拦截（不发起详情请求）。
- **R18 关 + 历史允许源（如 `#搜jm`）**：enum 仍只 `[pixiv, komiic]`（`effectiveAllowedSearchSources` 已与 visible 取交集）。
- **失败反馈**：AI 待下载队列里点单条下载失败时，SnackBar 可见（含原因）；`_startAll` 有成功/失败统计提示；均有 widget 测试断言。
- **测试**：`flutter test test/ai_comic_detail_json_test.dart test/ai_detail_unified_migration_test.dart test/ai_conversation_prompt_test.dart test/ai_auto_download_test.dart test/ai_download_list_page_test.dart test/ai_download_queue_test.dart` 全绿；`flutter analyze lib/foundation/ai lib/pages/ai` 干净。
- **不改坏**：`search_online`/`get_comic_detail`/`display_result_list` 行为不变；R18 隐藏源的既有拦截与测试不回归；JS 源仍 `unsupported source`。

## 8. 风险

- **R18 可见性回归**（高；已核实收窄逻辑生效，仍需测试锁死）：`download_comic` 去掉 `!r18OutputVisible` 门控后，enum 依赖 `constrainAiToolSchemasBySources` 收窄；必须加测试：R18 关时 enum 只有 pixiv/komiic，且传 R18 源被拦截。
- **「R18 关 + 会话允许源」组合**（已核实，不是风险）：`effectiveAllowedSearchSources`（`ai_conversation.dart:766-783`）已与 `_visibleAiSourceKeys()` 取交集 → enum 不会出现 R18 源。仍需测试锁住（见验收）。
- **pixiv/komiic 入队参数**：taskId 写死为 `'pixiv${raw.id}'` / `'komiic${raw.id}'`（`OnlineDownloadTask.taskId` 口径，`online_download_manager.dart:285-291`），title `raw.title`；不要用 picacg 那样把 `raw.id` 直接当 taskId。
- **allowedSources 对 `download_comic` 不硬拦**（既有缺口，本计划不新增）：`disallowedSearchSourceResult` 只认 `search_online`/`get_comic_detail`；enum 已收窄但模型硬传 permitted 外的源不会被拒。**本计划只保证 enum 收窄 + 可见性硬拦**（`disallowedUnlistedSourceResult` 已覆盖 `download_comic`）。
- **测试面大**：锁 4 源的断言散在 4-5 个测试文件（含提示词/auto/迁移/JSON），要逐处确认语义并改；不要放宽断言（改的是「口径从 4 到 6」，每条要说明）。
- **`search_by_image` 别被顺手放开**。

## 9. 执行约束

```text
执行 AI 必须遵守：

- 只执行本计划明确列出的范围；如遇到影响结果的不确定点、计划与项目冲突，或涉及破坏性/高风险操作，必须先向用户确认。
- 执行前先将顶部状态改为"执行中"，并更新"最后修改时间"。
- 执行前提炼本计划的核心目标与产品语义；涉及多模式、多角色、多数据源或多状态分支时，必须明确读取来源、操作目标、保存位置和失败处理。
- 执行时按用户可见的完整工作流验收，不能只改或只测单个接口、组件、按钮。
- 执行完成前按验收标准逐条自查；只完成部分能力时，不得标记为已完成。
- 不得删除、覆盖或重写本计划原文；执行结果只能按"执行者 + 时间"追加到文档末尾的"执行结果回写"区。
- 回写时必须同步更新顶部状态与"最后修改时间"：全部完成为"已完成"，仅部分完成或执行失败为"部分完成"，用户取消或明确不再执行为"已废弃"。
- 回写分事实层与经验层。事实层每次必填：验收/测试流程、实际完成内容、本轮执行边界（覆盖了什么 + 明确未覆盖什么及原因）、过程概述、是否遇到问题、未完成事项、相关文件/结果位置。
- 经验层按触发条件填，本轮真涉及即必填，未涉及标"本轮无"，不得整体省略：架构决策与理由（含被否决方案）、接口/行为契约、根因推理链（遇到问题时）、踩坑与"不要再走的路"、技术约束/铁律（标来源强度）、模块职责演变、残余风险/未验证假设。原因：本计划很可能在版本库之外、随会话易失，这些执行当下才掌握、事后从代码反推不出来的信息若不当场记下，后续更新长期文档时将永久丢失。
- 失败或部分完成后的修复应另开新计划，不修改本计划原文。
```

## 10. 执行结果回写

尚未执行。每次在文末按「执行者 + 时间」追加如下两层，不覆盖既有回写。

**事实层（每次必填）**：验收/测试流程与结果；实际完成；覆盖与未覆盖及原因；过程概述；问题；未完成事项；相关文件或结果位置。

**经验层（未触发逐项写“本轮无”）**：架构决策与否决理由；接口/行为契约及破坏后果；根因推理链；踩坑与不可再走的路径；技术约束和来源强度；模块职责演变；残余风险和未验证假设。

---

### 执行者：exec-ai-download-6src（实现）+ 主代理（补测/文档）+ G4 g4-review-125b · 时间：2026-12-26 17:10–18:15（Asia/Shanghai）

**事实层**

- **验收/测试流程与结果（主代理实跑 + G4 独立复跑，逐文件）**：
  - `test/ai_comic_detail_json_test.dart` **23** · `test/ai_detail_unified_migration_test.dart` **17** · `test/ai_conversation_prompt_test.dart` **26** · `test/ai_auto_download_test.dart` **13** · `test/ai_download_queue_test.dart` **9** · `test/ai_download_list_page_test.dart`（新增）**5** —— 全绿。
  - 另：`ai_conversation_test` 22、`ai_tool_plugins_page_test` 5 通过；`ai_local_library_query_test` 2 过 1 败（**既有环境失败**：tearDown `root.delete` 抛 `PathAccessException` errno 32，非断言失败，09/123/32 计划已记为 HEAD 既有，与 125 无关）。
  - `flutter analyze lib/foundation/ai lib/pages/ai` → **No issues found**。
  - G4 结论：**代码层通过**；唯一 must-fix 是「文档回写未做」（执行者 502 中断遗留）→ 即本条与下面三处文档（已补齐）。

- **实际完成**：
  1. **6 源白名单**（`ai_comic_detail_json.dart:26-33`）：`aiDownloadableSources` 加 `aiSourcePixiv` / `aiSourceKomiic`（JS 仍不在；注释同步）。
  2. **`download_comic`**（`download_comic_tool.dart`）：schema enum 6 源；`execute` switch 加 `aiSourcePixiv when raw is PixivComicInfo` → `enqueuePixiv(raw)`、`aiSourceKomiic when raw is KomiicComicInfo` → `enqueueKomiic(raw)`；**`taskId: 'pixiv${raw.id}'` / `'komiic${raw.id}'`、`title: raw.title`**；失败走 `enqueue.errorMessageWithoutNull`。
  3. **`AiDownloadQueue`**（`ai_download_queue.dart`）：`startDownload` 的 switch 加 pixiv/komiic 分支；`startDownload` 仍返回 `Future<bool>`，新增 **`startDownloadWithReason`**（返回 `({bool ok, String? error})`）承载原因；`startAll` 改返回 **`({int ok, int failed})`**（全仓唯一调用方是页面）。
  4. **R18 解耦**（`ai_conversation.dart:2663`）：`!r18OutputVisible` 现在**只**作用于 `search_by_image`；`download_comic` 不再整体移除，enum 由 `constrainAiToolSchemasBySources` 按可见源收窄（R18 关 → `[pixiv,komiic]`；R18 开 → 6 源）。`effectiveAllowedSearchSources` 已与 visible 取交集（G2 核实），历史 `#搜jm` 也不会漏 R18 源；隐藏源硬拦（`disallowedUnlistedSourceResult`）已覆盖 `download_comic`。
  5. **文案**（`display_result_list_tool.dart:26`）：items 说明「来源」改 6 源，与 enum 一致。
  6. **P1 队列失败反馈**（`ai_download_list_page.dart:167-196`）：`_startDownload` 失败 SnackBar「下载失败：<原因>」、成功「已加入下载队列」；`_startAll` 完成后 SnackBar 统计（「已开始 N 项，M 项失败」/「已开始 N 项下载」）；页面加 `@visibleForTesting` 可选注入（默认真实单例），新增 `test/ai_download_list_page_test.dart` 5 条断言 SnackBar 文案（含重入不弹空提示）。
  7. **测试更新**：按 §2 必改清单逐条改 4→6 口径（`ai_auto_download_test:250-274` R18 关仍含 `download_comic`、enum `== ['pixiv','komiic']`、`downloader.calls` 为空；`ai_conversation_prompt_test:296-321` enum `['picacg','pixiv','komiic']` / 子集 / 6 源全集；迁移测试拆「升级路径入队成功」+「白名单外仍失败」）。

- **覆盖与未覆盖**：
  - 覆盖：R18 开 6 源可入队（taskId/title 公式）、R18 关 enum 收窄 + 隐藏源拦截、`search_by_image` 仍移除、升级路径（旧队列里已有 pixiv/komiic 条目直接可下）、SnackBar 反馈、JS 仍 `unsupported source`。
  - **未覆盖**：① **真机验证**（无设备、未装机）——真机上 pixiv/komiic 详情取数→入队→下载落库全链路、R18 开关切换后 AI 工具表刷新；② 真实模型对 6 源 enum 的行为；③ G4 的 should-fix S2/S3/S4（见下）未修。

- **过程与问题**：执行子代理 `exec-ai-download-6src` 在最后跑回归时遇 **SERVER 502** 失败（无回写），代码与测试改动已落盘；主代理实跑 6 个测试文件全绿；G4 第一次也 502，重试 `g4-review-125b` 后通过。文档回写由主代理补。

- **未完成/遗留（G4 should-fix，未修）**：
  - **S2**：`startAll` 遍历时若条目正被单条 `startDownload` 下载中（`downloading` 集合），`startDownloadWithReason` 返回 `(false,'该条目正在下载中')` 会被计为 `failed` → 页面可能误报「已开始 N 项，M 项失败」。建议 `startAll` 跳过 `downloading` 条目不计数，或页面区分。
  - **S3**：`startDownloadWithReason` 的「详情取数失败/入队失败」error 文案未被直接断言（现只测白名单外+空队列）→ 建议补 `detailFetcher` 返回失败 → `error == errorMessage` 的断言。
  - **S4**：`ai_conversation.dart:398-400`「否则保留静态六源」的注释在 enum 即 6 源后不可达，可更新。
  - G4 提到的**工作树另有 7 个非 125 文件改动**（`lib/components/work_cover.dart`、`lib/foundation/local_favorites_auto_update.dart`、`local_favorites_update.dart`、`lib/pages/favorites/local_favorites.dart`、`main_favorites_page.dart` + 2 个 local_favorites 测试）——属 124 系列/并行会话，**不是本计划的改动**，提交时不要夹带。

- **相关文件**：`lib/foundation/ai/ai_comic_detail_json.dart`、`tools/download_comic_tool.dart`、`tools/display_result_list_tool.dart`、`ai_download_queue.dart`、`ai_conversation.dart`（仅 R18 门控）、`lib/pages/ai/ai_download_list_page.dart`；测试 6 文件 + 新增 `test/ai_download_list_page_test.dart`；文档 `docs/架构/00-总览.md`、`交接待办.md`、123 计划顶部索引。

**经验层**

- **架构决策与否决理由**：
  - 单一白名单 `aiDownloadableSources` 扩 6 源（不改名、不另建集合）——`addItems` 早已用 6 源 `isSupportedAiSource` 放行，白名单是唯一 4 源卡点；否决「为 JS 建第二个白名单」（JS 留给专门会话）。
  - R18 门控改为「只对 `search_by_image` 整体移除；`download_comic` 交给可见源收窄 enum」——否决「保留整体移除」（pixiv/komiic 本就在 R18 之外，用户明确要求 R18 关时也可用）；否决「为 download_comic 单独算一套可见性」（复用既有收窄链路即可）。
  - P1 失败反馈：`startDownload` 保持 `Future<bool>`（多个调用方），新增 `startDownloadWithReason`；`startAll` 返回统计（唯一调用方是页面）；页面加 `@visibleForTesting` 可选注入（`AiDownloadQueue` 是私有构造单例，不可注入）。
  - `taskId` 用 `OnlineDownloadTask.taskId` 的既有公式（`pixiv${id}` / `komiic${id}`），`enqueuePixiv`/`enqueueKomiic` 只返回 `Res<bool>`、没有 taskId——否决「像 picacg 那样用 raw.id 当 taskId」（否则 `get_download_status` 对不上）。
- **接口/行为契约**：
  - `download_comic` 的 `source.enum` 是**模型看到「哪些源可下载」的唯一来源**（description 与系统提示都不列源）→ enum 收窄错会让模型误判；破坏后果：模型以为不能下 pixiv。
  - R18 关时 `download_comic` 的 enum 必须恰好 `[pixiv,komiic]`；违反 → 模型看到不可见 R18 源（但 dispatch 前 `disallowedUnlistedSourceResult` 仍会拦）。
  - `allowedSources` 对 `download_comic` **无 dispatch 层硬拦**（既有缺口）→ 模型可硬传 permitted 外的源（enum 已收窄）。本计划不新增。
  - `addItems` 6 源放行 vs `startDownload` 白名单：**两处必须同口径**（曾经 6 vs 4 造成「可入队但下载必败且无提示」）。
- **踩坑与「不要再走的路」**：
  - ❌ 以为 `enqueuePixiv`/`enqueueKomiic` 返回 taskId（实际 `Res<bool>`）→ 从 `OnlineDownloadTask.taskId` 公式取。
  - ❌ 以为 `AiDownloadQueue` 可注入假实例（私有构造单例）→ 给页面加可选注入。
  - ❌ 只改 `_startDownload` 不管 `_startAll`（同症状）→ 一起处理。
  - ❌ 只改 `ai_conversation_prompt_test` 不改 `ai_auto_download_test:249-265`（后者同样锁「R18 关不暴露 download_comic」，会红）。
- **技术约束/铁律（来源：踩坑归纳）**：`download_comic` 的 enum 扩展后，`constrainAiToolSchemasBySources` 的「staticEnum 包含全部 orderedAllowed 才收窄」才能工作——**静态 enum 必须是 6 源全集**；`_getEnabledToolSchemas` 里 `effectiveAllowedSearchSources ?? visibleSources` 依赖前者已与 visible 取交集（勿单独改一处）。
- **残余风险/未验证假设**：① 真机未验（pixiv/komiic 真实详情→入队→下载落库、R18 开关即时生效）；② 真实模型在 enum 为 8 项（含别名归一）时是否稳定选对源；③ `startAll` 与单条下载并发的统计误差（S2）；④ 升级后旧队列里 pixiv/komiic 条目能直接下载——单测覆盖、真机未验。
