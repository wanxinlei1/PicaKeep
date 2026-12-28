状态: 已完成（参考、非执行）
类型: 审查
审查时间: 2026-12-02 01:42
作者: 审计划子代理（g3-review-plan-44，G2 独立门禁）
被审对象: `docs\计划\round-01\44-计划-本地收藏komiic打开与提示归属修复.md`（445 行，状态「待执行」）
关联计划: 44（被审）；43 审查（`43-审查-调研核验-本地收藏komiic打开与提示归属.md`，结论「通过」）；01 调研（`docs\调研\本地收藏打开与提示归属/01-调研-本地收藏komiic打开失败与提示归属.md`）
性质: 只读复核；未改 44、未改任何代码/测试；未运行 flutter/dart/build/test/adb；未 git 写；未派子代理。

结论: **需修复**
是否可交: **否**（4 条 must-fix 修好、should-fix 顺手吸收后可交；方向与五条裁决成立，不需要重写）

---

# 45 · 计划审查：本地收藏 Komiic 打开与提示归属修复（44）

> 独立审查，不复用作者结论。逐项核对了规范完整性、五条裁决落实、关键 `文件:行号`、测试契约、范围边界、风险与可执行性。

## 1. 一句话裁决

计划的**方向与五条裁决全部成立**（S1 打开映射、hash type 前置、Overlay 提示、S2 三项映射、候选 id），元数据头与规范 B 区内联也达标；但存在 **1 处基于错误代码事实的 P0 设计（会把本地搜索收藏夹路由目前正常的提示改成静默）+ 2 处遗漏（type 判定清单漏一处、既有测试契约漏一条）+ 1 处 S3 清点口径大于改动范围**，按门禁判 **需修复**。改法都是局部补丁，不推翻计划。

## 2. must-fix（4 条）

### MF-1｜`44…:279`（连带 `:154`、`:289`、§3.4 第 116 行）— P0 提示绑定只挂 `ComicsPageView`，`LocalFavoritesFolder` 并不渲染它；按计划执行会把该路由目前能显示的提示改成静默

- **问题**：计划称「收藏 tab 与 `LocalFavoritesFolder` 都渲染此 `ComicsPageView`，两个入口都覆盖」，并据此只在该 State 做 `bindFeedbackContext`。实读不成立：`LocalFavoritesFolder` 自建 `GridView` + `LocalFavoriteTile`，组件树里没有 `ComicsPageView`。`_notify` 改成「没有 `feedbackContext` 就 return」后，该路由里 `notify` 的提示会静默丢失；而该路由**有 Scaffold**，改造前这些提示是能正常显示的——属于明确的反向回归，且直接违背 §6.3-6「不得使其退化」。
- **证据**：`lib/pages/favorites/local_favorites.dart:1235-1236` 是 `ComicsPageView` 定义；全仓 `ComicsPageView(` 构造点只有 `lib/pages/favorites/main_favorites_page.dart:2208`（夹内容页）；`local_favorites.dart:2301-2312`（`LocalFavoritesFolder.build`）→ `:2314-2315`（`Scaffold`）→ `:2378-2408` 自建 GridView → `:2423` `LocalFavoriteTile`，全链无 `ComicsPageView`；入口在 `lib/pages/local_search_page.dart:335`。该路由内的 `notify` 调用至少 `local_favorites.dart:1042`（取消收藏失败）、`:2277`（批量取消收藏失败）、`:2660`/`:2710`（`copyAllTo`）。
- **改法**：在该路由的 `_LocalFavoritesFolderState.initState`/`dispose` 也登记/清理 `feedbackContext`（与 `ComicsPageView` 用同一 `identical` 校验）；或让 `_notify` 在 `feedbackContext == null` 时回退到 `ScaffoldMessenger.maybeOf(App.globalContext)`（主 tab 无 Scaffold 时仍自然静默，符合「优于串页」的取舍）。验收补一条：`LocalFavoritesFolder` 路由内触发 notify → 提示可见。

### MF-2｜`44…:142`、`:338`（连带 §6.3-4 `:248`）— type 等价替换清单漏 `:219-221`，且验收 grep 口径不可满足

- **问题 1**：计划说「`local_favorites.dart` 内所有 `comic.type == FavoriteType.komiic`（`:184`、`:236`）」，漏了第三处直接判定 `:221` 的 `comic.type != FavoriteType.komiic`。P1 补 `komiic<id>` 候选后，已下载的 Komiic 收藏会命中 `FavoriteOpenLocal`，而 `:219-221` 对 hash type 判 false → 走 `:222-223` 抛「已下载，已跳过」，与 picacg/jm 在该分支继续进章节选择的行为不一致；同时与「页面层不再直接比较」的完成口径冲突。
- **问题 2**：§7.1-2 的验收 `rg -n "== FavoriteType\.komiic" … → 0 命中` 会命中合法且必要的 `:194 spec.kind == FavoriteType.komiic`；而 §8.7 又允许「保留 `_resolveLocalFavoriteBatchTarget`/`_buildLocalFavoriteBatchPage`」——一旦保留，这条验收永远不可能 0 命中，执行 AI 会误判失败或被迫乱改。
- **证据**：实读 `local_favorites.dart:183-198`（两函数）、`:219-221`（`FavoriteOpenLocal` 分支的 picacg/jm/komiic 白名单）、`:222-223`（skip 抛出）、`:235-246`（Komiic 桥接分支）。§6.3-4 只说删除两函数，未列调用点 `:225`、`:230`、`:239`、`:240` 与 `:219-221` 的迁移。
- **改法**：把 `:219-221` 列入统一替换；验收 grep 改为 `comic\.type\s*[!=]=\s*FavoriteType\.komiic`，并显式写明 `spec.kind == FavoriteType.komiic` 属允许项；删除 §8.7 的「可保留」分叉（写成硬步骤），并列出删除后的 4 个调用点与 `:219-221`、`:235-246` 的改法。

### MF-3｜`44…:156`、`:322`、`:347-350` — 漏一条既有测试契约：`test/local_favorite_update_info_test.dart:234-248` 明断言 Komiic「不支持更新」

- **问题**：P1 给 `favoriteSourceKeyForType` 补 `8`/hash→`'komiic'` 与 `9`→`'pixiv'` 后，该测试会直接变红；计划只点名了 `test/local_favorite_cover_open_test.dart:77-82`，未点名这条，验收「定向测试全绿」因此执行时会出现计划未覆盖的红。
- **证据**：`test/local_favorite_update_info_test.dart:234-248`：用例名「只有四源被认为支持更新」，循环里含 `FavoriteType.komiic` 并断言 `favoriteSourceKeyForType(type.key)` 为 null、`supportsFavoriteInfoUpdate(type.key)` 为 false；映射实现见 `lib/foundation/local_favorites_update.dart:59-72`。
- **改法**：§6.5-1 与 §7.2-4 点名该测试，给出改后断言（komiic/hash→`'komiic'`、pixiv/hash→`'pixiv'`；hitomi/htManga/copyManga 仍 null），并在 §8.6「既有测试契约变更」补这一条。

### MF-4｜`44…:152-154`（连带 `:34`、§7.3-2、§5）— S3「任何失败/降级提示」的 `ScaffoldMessenger` 清点不完整，改完仍会丢提示，验收口径大于改动范围

- **问题**：计划把 S3 目标写成「任何失败/降级提示显示在触发它的收藏页」，但清点只覆盖 `_notify`、`_updateSelectedComics:1654-1657` 与 `_RemoteFavoriteTile._open`。同一无 Scaffold 收藏 tab 里还有多处 `ScaffoldMessenger`：`main_favorites_page.dart:985-990`（复制收藏夹结果）、`:1157`（删收藏夹结果）、`:1833-1835`（夹批量更新汇总，走 `buildLocalFavoriteUpdateSummary`，正是本次 P1 会改文案的那条），以及 `network_favorites_page.dart:471`、`favorite_group_actions.dart:522`。按 P0 只改上述三处，这些操作在收藏 tab 上仍不可见，S3 不能宣称完成。
- **证据**：实读上述行；`main_favorites_page.dart` 全文件仅 `:3426`、`:3538` 两个独立重排页有 `Scaffold(`，`MainFavoritesPage.build`（`:2834` 起）无 Scaffold。
- **改法**：二选一并写死：(A) 纳入 P0，逐处改用 `showOperationFeedback`（context 用各 State 自身，均在路由内）；(B) 明确把「非 notify 的夹级复制/删除/更新提示」写进 §5「不执行」+ §4.3 P2 待办，并把 §1-3、§7.3-2 的「任何」改成「本次覆盖的 notify 链路」。建议取 (A)，否则 S3 与「提示归属」主题的闭环不完整。

## 3. should-fix（不阻断）

1. **`44…:275`**：`_notify` 一律传 `failed: true`，会把「未选择可下载章节」「该章节已下载或排队，已跳过」「未选择可下载章节」等信息/中性提示染成失败态（`OperationFeedbackStatus` 有 `success/partial/failed`）。建议 helper 增加状态形参，`_notify` 默认 success/中性、错误路径显式 failed，并在 §8.4 写明这层语义映射。
2. **`44…:279`、`:372-374`**：`feedbackContext` 是单静态字段，「收藏 tab 保活 + 本地搜索夹页」同时存在时会互相覆盖，`clearFeedbackContext` 用 `identical` 只能保证不误清，不能保证返回后重新绑定；且「若 dispose 时 context 仍可用；否则在 deactivate 时清」表述含糊。建议按 `ModalRoute` 维护 context（或 bind 时记录 route、notify 时取当前 route 的绑定），并补一条「两入口先后打开/返回后 notify 仍可见或明确静默」的测试。
3. **`44…:323`**：测试夹具引用 `test/batch_download_feedback_*` **不存在**。现有可参考：`test/favorite_export_entries_test.dart:235`（pump `ComicsPageView`）、`test/local_favorites_selection_frame_test.dart:265`、`test/operation_feedback_test.dart:94`（`showOperationFeedback(kind: OperationFeedbackKind.localFavorite)` 断言范式）。
4. **行号漂移**：`main_favorites_page.dart` 那段错误注释实为 `:3034-3035`（计划 §3.4/§6.3-5 写 `:3031-3034`）；`main.dart` 的 `MaterialApp` 实为 `:596-598`（计划 `:592-658` 可接受但偏宽）。抽验其余 29 条一致，不要求全改，但错误注释那段建议精确。
5. **`44…:138`、`:209`、`:223`**：`favoriteTypeEquivalentKeys` 注释称「只读视图」，实际返回新 `Set`（可变副本），措辞改「返回副本」；函数位置写「在 `FavoriteType` 类附近（`_equivalentFavoriteTypeKeys :75-93` 之后）」自相矛盾（`FavoriteType` 在 `:203-243`），建议写「文件级、紧跟 `_canonicalFavoriteTypeIdentity`（`:95-104`）之后」；§6.2-2 的「由 const FavoriteType 构造」不成立（`'Komiic'.hashCode` 非 const 表达式），应写 `FavoriteType('Komiic'.hashCode)`（非 const）。
6. **`44…:162`、`:304-316`、`:349`**：候选快照只列 1/2/3/4/6/9，漏 0（picacg）、7（copyManga）与 default/声明式源；且 canonical 归一后 **pixiv hash 行会从 `default` 改走 `case 9`**，原本 `_addCustomFavoriteCandidates(..., null)` 产生的 legacy 候选不再生成——计划「不影响 9/default 现有行为」的声明不准确。建议 case 9 保留 `_addCustomFavoriteCandidates(candidates, target, null)`（或补 `FavoriteType(9)` 与 `'pixiv'.hashCode` 双快照用例），快照清单补 0/7。
7. **`44…:156`、`:322`**：`test/local_favorite_cover_open_test.dart:86` 的用例名「四个内置源各自构造正确页面」需同步改「五个内置源」；§6.5-1 说的「组标题」实为用例标题（`:77` 的「无网络层的源一律不可用（U06）」）。
8. **`44…:150`、`:247-248`**：`resolveOpenTarget` 的 supports 列表替换写成「`favoriteTypeEquals(comic.type, FavoriteType.komiic)` 等」，「等」含糊。建议逐条列出 `local_favorites.dart:481-485` 五个比较的替换，并说明 Pixiv legacy hash 是否纳入（纳入更一致，不纳入也不会犯错，但要写死）。
9. **`44…:371`（风险区）**：建议补一条「`candidateDownloadIds` 归一化对历史 hash 行的兼容」并要求用 hash 形态快照验证（与 should-fix 6 同源），避免 P1 只在 `FavoriteType(8)`/`FavoriteType(9)` 上验。

## 4. 五条裁决落实核对

| 方向 | 落实 | 判定 |
|---|---|---|
| a 第一步＝统一 type 等价 | §0-6a、§4.1-1、§6.2 把类型等价放在 S1 之前（执行顺序 §6: 基线→类型→S1/S3）；明确选「公开等价判定」而非 `fromRow` 归一，给出理由（去重/写回/导入导出/`server_app_favorites.dart:483` 读 int type 契约）与回归清单 | **落实**（清单漏 `:219-221` 见 MF-2；`fromRow` 否决理由成立） |
| b 复用 Overlay 轻提示 | 复用 `operation_feedback.dart:57-65`；明确**不采用**主 tab 常驻 Scaffold、**不设** `scaffoldMessengerKey`；覆盖 `_notify`（`:497-512`）与 `:1654-1657` 两处（行号实读一致）；顺带远程 tile | **落实**（覆盖面事实错误 + 清点不足见 MF-1/MF-4） |
| c/e 更新信息映射 | `favoriteSourceKeyForType` 补 `8`+hash→`'komiic'`、`9`→`'pixiv'`（`'komiic'` 与 `ComicSource.key` 实读一致）；同步汇总 `:210-211` 与对话框 `:76-80` | **落实**（漏既有测试契约见 MF-3） |
| d 下载候选 | `_buildFavoriteDownloadIdCandidates` 补 `case 8`：`komiic<id>`（`online_download_manager.dart:216-217` 实读一致）与 `Komiic-<id>`，`Set` 幂等，声明不误伤其它源 | **落实**（快照范围见 should-fix 6） |
| P0/P1/P2 | P0＝打开+提示归属+type 判定；P1＝下载选中/更新信息；P2＝文档与待办 | **一致**，无 P2 混入 P0 |

## 5. 规范核对

- 元数据头：状态/类型/创建时间/最后修改时间/来源作者/关联计划/涵盖/编号说明/执行口径齐；状态「待执行」与编号 44 未占用（目录最大 43）一致。**达标**。
- `## 执行约束`：与《计划模式规范草案》B 区（`.md` 第 311-324 行）逐条比对，10/10 条逐字一致（含经验层 8 项与「原因：…」长句）。**达标**。
- `## 执行结果回写`：事实层 7 项 + 经验层 8 项（含「残余风险/未验证假设」「跨轮诊断模式（可选）」）完整。**达标**。
- 占位词扫描：命中的「大概执行过程」「很可能在版本库之外」「可能不同（风险陈述）」均为 B 区/回写模板内联或风险句，不是计划自撰的不确定占位，**不计缺陷**。
- 正文结构：目标/用户意图/事实基线/执行范围/不执行/步骤/验收/风险/诊断/约束/回写齐。**达标**。

## 6. 独立核对

### 6.1 实读清单（当前工作树）

- `lib/pages/favorites/local_favorites.dart`：90-362、400-559、558-617、1030-1099、1270-1359、1350-1529、1525-1714、1790-1969、2000-2099、2290-2334、2335-2454、2636-2715 及各 grep 命中点。
- `lib/foundation/local_favorites.dart`：40-299、390-449 及全文件符号 grep。
- `lib/foundation/local_favorites_comics.dart:1-35`；`lib/foundation/local_favorites_update.dart:45-220`；`lib/foundation/batch_download_session.dart:118-147`。
- `lib/pages/favorites/main_favorites_page.dart`：2160-2229、2830-2869、2935-3049、975-1009、1148-1182、1785-1854 及 `ScaffoldMessenger`/`Scaffold(` grep。
- `lib/pages/favorites/network_favorites_page.dart:471`、`favorite_group_actions.dart:522`（grep 定位）；`lib/pages/local_search_page.dart:335`。
- `lib/components/operation_feedback.dart:1-120`；`lib/components/navigation_bar.dart:195-234`；`lib/components/local_favorite_update_dialog.dart:65-94`。
- `lib/pages/download_page.dart:745-759`；`lib/pages/main_page.dart:303-352`；`lib/pages/main_pane_host.dart:100-137`；`lib/foundation/app.dart:35-54`；`lib/main.dart:590-614`。
- `lib/comic_source/comic_source.dart:110-139`；`lib/comic_source/built_in/komiic.dart:1-60,130-168`；`lib/comic_source/built_in/pixiv.dart`（`loadComicInfo` grep）。
- `lib/foundation/online_download_manager.dart:195-234`；`lib/pages/online_comic/komiic_comic_page_v2.dart:1-75`；`lib/pages/image_favorites_open.dart:255-374`；`lib/pages/history_open.dart:178-207`；`lib/server/server_app_favorites.dart:470-499`。
- `test/local_favorite_cover_open_test.dart:20-189`；`test/local_favorite_update_info_test.dart:215-284`；`test/` 内相关符号与夹具 grep。
- SDK `E:\SDK\flutter_windows_3.38.5-stable\flutter\packages\flutter\lib\src\widgets\overlay.dart:600-616`。

### 6.2 抽验表（30 条，判定口径：一致＝覆盖且含义吻合；漂移＝行号偏差；错误＝内容对不上）

| # | 计划引用 | 实读结果 | 判定 |
|---|---|---|---|
| 1 | `local_favorites.dart:109-155` | `resolveOnlineTargetSpec` 109-154（jm/nhentai/pixiv/picacg/ehentai 五源），`:153-154` 注释+`return null` | 一致 |
| 2 | `:158-165` | `buildOnlineComicPage` 158-164 五源，165 `return null` | 一致 |
| 3 | `:183-191`、`:193-198` | 两处 Komiic 专用桥接（`_resolveLocalFavoriteBatchTarget`/`_buildLocalFavoriteBatchPage`） | 一致 |
| 4 | `:235-246` | `else if (target is FavoriteOpenUnavailable && comic.type == FavoriteType.komiic)` 在 235-236，`:245-246` 抛 skip | 一致 |
| 5 | `:478-492`（文案 `:486`/`:487`/`:492`） | spec null 478-488；page null 490-493；五源文案 486、其余 487 | 一致 |
| 6 | `:497-512`（方法体 `:503-509`） | `App.globalContext`+`ScaffoldMessenger.maybeOf(...).showSnackBar` | 一致 |
| 7 | `:515-592`、`:522-549` | `open` 519-562（Pixiv 分支 522-549）；`read` 566-592 | 一致 |
| 8 | `:1049-1059` | `_handleTap`：`onTap` 优先、`settings[52]` 走 `_read`/`_openComic` | 一致 |
| 9 | `:1357-1365`、`:1388-1514` | `_enterDownloadSelectionMode` 选中后 `_prepareLocalBatchComic`；准备函数含 `:1400-1405` 登录门、`:1503-1511` catch notify | 一致 |
| 10 | `:1530-1571`/`:1566-1567`、`:1638-1664`/`:1654-1657`、`:1670-1686` | 汇总 notify；`_updateSelectedComics` 用 `ScaffoldMessenger.of(context).showSnackBar`；导出 push 配置页 | 一致 |
| 11 | `:1841-1846`、`:1847-1851`、`:1827-1840`、`:1881-1941`（`:1891-1892`/`:1898`/`:1905-1909`/`:1928-1931`） | 更多按钮无 enabled；删除/移动/复制条件；面板三项 enabled 与锚点早退 | 一致 |
| 12 | `:2030-2050`、`:2301-2312`/`:2314-2315` | `ComicsPageView.build` 无 Scaffold；`LocalFavoritesFolder` 有 Scaffold | 一致 |
| 13 | `foundation/local_favorites.dart:55-65/75-93/95-104/106-109/203-243/238-239/402-403/415-422/424-433` | 映射、等价集合、字符串身份、storage key、FavoriteType 全集与 `==`、候选入口、fromJson/fromRow 不归一 | 一致 |
| 14 | `:147-200`（`default :194-197`、`_addCustomFavoriteCandidates :137-145`） | switch 用原始 type；Komiic 8/hash 落 default → `Komiic-<target>`+legacy 键，不含 `komiic<id>` | 一致 |
| 15 | `local_favorites_comics.dart:14`、`:8-29`/insert `:15-17` | `_insertComic` 用 `_preferredStorageTypeKey(comic.type.key)` 后 insert | 一致 |
| 16 | `local_favorites_update.dart:59-72`、`:54-58`、`:136-141`、`:208-219`/`:210-211` | 只认 0/1/2/6；过时注释；loader null→unsupported；四源文案 | 一致 |
| 17 | `local_favorite_update_dialog.dart:76-80` | 写死四源说明 | 一致 |
| 18 | `download_page.dart:751` | `Widget page = Scaffold(` | 一致 |
| 19 | `operation_feedback.dart:57-65`、`:39-55`（`:48`） | `showOperationFeedback` 签名；`beginOperationFeedback` 内 `Overlay.of(context, rootOverlay)` | 一致 |
| 20 | `navigation_bar.dart:218-221` | 注释「主 tab 树里没有 Scaffold…改用 OverlayEntry 轻提示」+`showOperationFeedback` | 一致 |
| 21 | `app.dart:43-45`；`main.dart:592-658` | `globalContext => navigatorKey.currentContext`；`MaterialApp` 596-598 无 `scaffoldMessengerKey`（全 `lib` grep 0 命中） | 一致（范围近似） |
| 22 | `online_download_manager.dart:213-217` | `case 'Komiic': return 'komiic${_komiicInfo!.id}'` | 一致 |
| 23 | `komiic.dart:139-151/155/167` | `loadComicInfo` 139-151、`comicPageBuilder` 155、`idMatcher` 167 | 一致 |
| 24 | `image_favorites_open.dart:351-363`、`_komiicRawId :267-289` | Komiic 在线详情分支 351-363；id 归一 267-289 | 一致 |
| 25 | `history_open.dart:188-189` | 注释「…Komiic 还是 hashCode」 | 一致 |
| 26 | `server_app_favorites.dart:483` | `type: FavoriteType(_readIntValue(payload['type']) ?? 0)`（实际文件 `lib/server/server_app_favorites.dart`，计划未带路径） | 一致 |
| 27 | `test/local_favorite_cover_open_test.dart:77-82` | 「无网络层的源一律不可用（U06）」含 `FavoriteType(8)` isNull（`:81`） | 一致 |
| 28 | `main_favorites_page.dart:3018-3022`、`:3025-3030` | 两处 `ScaffoldMessenger.of(context).showSnackBar` | 一致 |
| 29 | `main_favorites_page.dart:3031-3034`（错误注释） | 注释实为 `:3034-3035`（「Use the tile's BuildContext (which has a Scaffold ancestor)…」） | **漂移** |
| 30 | `44…§3.4 第 116 行`「`LocalFavoritesFolder` 与收藏 tab 共用同一份代码/ComicsPageView」 | `LocalFavoritesFolder` 自建 GridView，**不渲染** `ComicsPageView`；且该路由 Scaffold 正是提示能显示的原因 | **错误**（见 MF-1） |

另：SDK `widgets/overlay.dart:610-615`（`Overlay.maybeOf`→`_RenderTheaterMarker.maybeOf`）**一致**；SDK `:2226-2250` 未逐行核（结论有项目内 `navigation_bar.dart:218-221` 同构佐证，不影响判定）。

### 6.3 是否越界

- **未越界**：不改 `base.dart`/settings 槽/默认值/网络层/数据库 schema/构建配置；不改既有公开契约（只在 `foundation/local_favorites.dart` **新增** 3 个文件级函数，属新增 API 面，非破坏性，且计划 §4.3 要求同步架构页与回写区）；P2 文档任务与 P0 分离。
- **与 41 无写冲突**：41 只动 `lib/pages/reader/*`、`test/reader_*`/`settings_commit*`；44 动 `lib/pages/favorites/*`、`lib/foundation/local_favorites*.dart`、`lib/components/local_favorite_update_dialog.dart`；共同出现的 `history_open.dart`/`base.dart` 在 41 与 44 中都只是证据引用。两者可并行执行。
- 与 43/01 的关系：44 完整继承 43 的五条方向与「方向 a 必须先处理 hash type」硬提醒，无方向性偏差。

## 7. 测试与验收核对

- 可复跑性：静态 grep 白名单 + 定向 `flutter test` + 真机项 + 「部分完成」判定齐（§7.1-7.4）；真机项明确 debug/profile、保留数据、明确设备 ID、禁 release，与 `AGENTS.md` 一致。**达标**。
- 既有契约：点名 `test/local_favorite_cover_open_test.dart:77-82` 并给改后断言（Komiic 数字 target→非 null、kind.key==8、非法 id 仍 null）**达标**；漏 `test/local_favorite_update_info_test.dart:234-248`（**MF-3**）。
- 新增测试：`test/local_favorite_type_equiv_test.dart`、`test/local_favorite_notify_page_test.dart` 给了断言方向（**非**「验证功能正常」）**达标**；夹具引用 `test/batch_download_feedback_*` 不存在（should-fix 3）；`notify` widget 用例依赖「pump 收藏页后 `_notify` 能取到已绑定 context」，与 MF-1 的绑定方案同批修。
- `flutter analyze` 口径：§7.1-1「0 error，新增 warning/info 与基线一致或更少」≈「触碰文件 0 新增」，**达标**；但 §7.1-2 的 grep 口径需按 MF-2 修正。

## 8. 风险覆盖核对

| 要求风险 | 计划位置 | 判定 |
|---|---|---|
| hash type 跨 SDK/跨平台/哈希碰撞 | §8.2（正确采用 43-S3 的「同构建稳定、跨重启不变」结论） | 覆盖 |
| `fromRow` 归一破坏写回/去重/导入导出/服务端 API | §4.1-1、§8.1（点名 `server_app_favorites.dart` int type） | 覆盖 |
| 两套提示视觉（Overlay vs SnackBar）统一 | §8.4 | 覆盖（但 `_notify` 状态语义见 should-fix 1） |
| Komiic 未登录/源停用文案 | §7.3-3、§6.4-4 | 覆盖 |
| 旧测试断言同步 | §8.6 | **部分**（漏 MF-3 那条） |
| 批量入口去重风险 | §8.7 | 覆盖但**与 §7.1 验收自相矛盾**（MF-2） |
| 本地搜索路由不退化 | §8.10、§6.3-6 | **声明覆盖、事实不成立**（MF-1） |
| 构建/安装约束 | §8.11 + §执行约束 + `AGENTS.md` | 覆盖 |

## 9. 可执行性

- 步骤基本到「文件/函数/行/断言」级，执行顺序（基线→类型→S1/S3→P1→测试→文档）合理，冲突时停止并回写的兜底有。
- 阻碍开工/易走偏的点集中在 MF-1（错误前提会导致反向回归）、MF-2（清单与验收不一致）、MF-3（漏测试契约）、MF-4（S3 口径大于范围）；四处都是局部补丁，修完即可交。
- 额外建议执行 AI 顺手补的：§6.3-4 删除两函数后的 4 个调用点（`:225/:230/:239/:240`）与 `:219-221`/`:235-246` 的精确改法；以及 `test/local_favorite_cover_open_test.dart:86` 用例名改「五个内置源」。

## 10. 是否可交

**否。** 按当前原文执行，会在 `LocalFavoritesFolder` 路由引入提示静默回归（MF-1）、留下 hash type 判定死角与不可满足的验收（MF-2）、漏掉会变红的既有测试（MF-3），且 S3 的「任何提示」目标与改动范围不一致（MF-4）。这 4 条修好后即可交，方向与五条裁决无需返工。

> 本审查未运行 flutter/dart/build/test/adb；行号以当前工作树 `D:\Flutter_Projucts\PicaComic\PicaKeep` 为准；未改 44、未改任何代码/测试、未 git 写、未派子代理。