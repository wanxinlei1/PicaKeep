状态: 已完成（参考、非执行）
类型: 复审
复审时间: 2026-12-02 01:53
作者: 审计划子代理（g3-review-plan-44，G2 独立门禁）
被审对象: `docs\计划\round-01\44-计划-本地收藏komiic打开与提示归属修复.md`（修订后 497 行，文末「修订记录（按 45 审查 must-fix）」）；对照 `45-审查-计划审查-本地收藏komiic打开与提示归属修复.md`
性质: 轻量复审（只核 45 的 4 条 must-fix 是否闭环、修订是否引入新错误/越界/回归）；只读；未改 44、未改代码；未跑构建/测试；未派子代理。

结论: **需修复**
是否可交: **否**（3 条 must-fix 修好即可交；方向与 43 五条裁决、45 的 4 条修订方向均未走偏）

---

# 46 · 复审：44 计划修订（对照 45 审查）

## 1. 一句话裁决

4 条 must-fix 中 **MF-3 已闭环**；**MF-2 的核心（补 `:219-221`、改 grep 口径、删除重复桥接）已闭环，grep 口径确实可满足**，但硬步骤把通用分支一起删了、且两处「允许项」仍指向被删行；**MF-1、MF-4 只做了部分闭环并引入新问题**：MF-1 的 SnackBar 回退仍走根 messenger（串页通道未除，且与 §8.5 自相矛盾）；MF-4 方案 (A) 让 `main_favorites_page.dart` 调 `local_favorites.dart` 的文件级私有 helper（跨库不可编译），并仍漏 `local_favorites.dart:907` 这一无 Scaffold 收藏 tab 站点。判 **需修复**。

## 2. 闭环表

| must-fix | 判定 | 证据（抽读行号） |
|---|---|---|
| **MF-1**（提示绑定只挂 `ComicsPageView`） | **部分闭环** | 事实已纠正且实读一致：§3.4 行 116 改为「`LocalFavoritesFolder` 自建 `Scaffold :2314-2315` + `GridView :2378-2408` + tile `:2423`，不渲染 `ComicsPageView`；`ComicsPageView` 定义 `:1236`、唯一构造点 `main_favorites_page.dart:2208`」。方案取「`feedbackContext==null` 回退 `ScaffoldMessenger.maybeOf(App.globalContext)`」（§4.1-3:167、§6.3-2b-2:282-300），但该回退仍是原 S3 通道（见 must-fix-1），且 §8.5（`:408`）仍写「为 null 直接 return（静默）」——代码与风险条款矛盾。 |
| **MF-2**（type 清单漏 `:219-221` + grep 不可满足） | **闭环（但硬步骤范围有误，见 must-fix-2）** | 已补第三处判定并列为 P0：§4.1-1:146、§6.3-2a-4:162/265；grep 改为 `rg "comic\.type\s*[!=]=\s*FavoriteType\.komiic"`（§7.1-2:371）——实读 `local_favorites.dart:184/219-221/236` 三处，按计划（删两函数、删 Komiic 分支、改白名单）后该 pattern **确实可 0 命中**；`spec.kind ==` 不在 pattern 内，不受影响。但 `:235-246` 整段删除误含通用分支；§4.1-1:148 与 §7.1-2:371 的「允许项 `:194`」与「必须删除 `_buildLocalFavoriteBatchPage`」矛盾。 |
| **MF-3**（漏既有测试 `local_favorite_update_info_test`） | **闭环** | §6.5-1:355、§7.2-4:382、§8.6:409 三处点名 `test/local_favorite_update_info_test.dart:234-248`，给出改后断言（`favoriteSourceKeyForType(8/'Komiic'.hashCode)=='komiic'`、`(9/'pixiv'.hashCode)=='pixiv'`、`supportsFavoriteInfoUpdate` 为 true、hitomi/htManga/copyManga 仍 null）。实读该测试 `:234-248` 与此前 45 审查所列一致。 |
| **MF-4**（S3 清点不完整） | **部分闭环** | 已取方案 (A) 并把 5 处纳入 P0：`main_favorites_page.dart:985-990`、`:1157`、`:1833-1835`、`network_favorites_page.dart:471`、`favorite_group_actions.dart:522`（§4.1-3:167、§6.3-2b-7:314-318）。但实现写法不可编译、仍漏一处站点、预期 diff 范围未同步（见 must-fix-3）。 |

## 3. must-fix（3 条）

### must-fix-1｜`44:167`、`:282-300`、`:408` — MF-1 的 SnackBar 回退未除串页通道，且与 §8.5 自相矛盾

- **问题**：`_notify` 在 `feedbackContext==null` 时回退 `ScaffoldMessenger.maybeOf(App.globalContext)?.showSnackBar(...)`。`App.globalContext` 是 Navigator 自身 context（`foundation/app.dart:43-45`），`maybeOf` 拿到的是 MaterialApp 级根 messenger（`main.dart:596-598` 未设 `scaffoldMessengerKey`），语义与改造前完全相同：根 messenger 只挂到已注册 Scaffold。主 tab 子树无 Scaffold 时，debug 下 `showSnackBar` 触发 SDK 断言（`scaffold.dart:318-322`，`_scaffolds.isNotEmpty`），profile/release 下入队；若用户之前访问过「已下载」tab（`MainPaneHost` 保活其 `Scaffold :751`），队列会被领走——**即用户原报的「提示串到已下载」仍可能复现**。这与 45 审查 MF-1 的「不串页、不退化」目标相悖。
- **同时**：§8.5（`:408`）仍写「页面切走/销毁后为 null，`_notify` 应直接 return（静默）」，与 §6.3-2b-2 的回退代码直接矛盾；执行 AI 无法同时遵守。
- **证据**：SDK `E:\SDK\flutter_windows_3.38.5-stable\...\material\scaffold.dart:318-322`；`lib/foundation/app.dart:43-45`；`lib/main.dart:596-598`（全 `lib` grep `scaffoldMessengerKey` 0 命中）；`main_favorites_page.dart` build `:2834-2857` 无 Scaffold（全文件 `Scaffold(` 仅 `:3426`、`:3538` 两个独立重排页）；下载页 Scaffold `download_page.dart:751`。
- **改法**：去掉根 messenger 回退，改为**两个宿主都绑定**：除 `ComicsPageView`（`local_favorites.dart:1302`/`:1327`）外，在 `_LocalFavoritesFolderState.initState/dispose`（`:2081-2095`，该路由自带 Scaffold）同样 `bindFeedbackContext`/`clearFeedbackContext`；`feedbackContext==null` 回到「直接 return（静默）」。同步改 §8.5，并补一条 widget 测试：主 tab 无绑定时 `notify` 不抛断言、不产生根 messenger 排队（可用 fake ScaffoldMessenger 记录）。若坚持保留回退，必须加「当前路由确有 Scaffold」判据（不能从 Navigator 自身 context 判断），并写进 §8.5/§7.2。

### must-fix-2｜`44:148`、`:157-161`、`:264`、`:371` — 删除范围误含通用分支；「允许项」指向被删行，与硬删除矛盾

- **问题 1**：§4.1-2:160-161 与 §6.3-2a-4:264 都写「`:235-246` 整段删除」。实读 `local_favorites.dart`：`:235-236` 是 Komiic 专用条件、`:237-244` 是其函数体，而 **`:245-246` 是通用**的 `else if (target is FavoriteOpenUnavailable) throw skip(target.reason)`。按「整段删除」执行，hitomi/htManga/copyManga/default 的批量失败原因会从「其来源暂不支持在线打开」变成 `:250` 的「无法识别此收藏来源」，与 §7.3-6「其它源行为不变」矛盾。
- **问题 2**：§4.1-1:148 与 §7.1-2:371 仍把 `_buildLocalFavoriteBatchPage` 的 `:194 spec.kind == FavoriteType.komiic` 列为「允许项/保留直接比较」，但 §4.1-2、§6.3-2a-4、§8.7 是硬删除该函数——同一计划「保留」与「必须删除」并存，执行 AI 可能保留重复桥接，直接破坏 MF-2 的收敛目标（grep 仍能过，但两套口径复活）。
- **证据**：实读 `local_favorites.dart:235-246`（235-236 条件 / 237-244 体 / 245-246 通用分支）、`:193-198`（被删函数）。
- **改法**：删除范围改「删除 Komiic 专用分支 `:235-244`，**保留 `:245-246` 通用 unavailable 分支**」；删掉 §4.1-1 / §7.1-2 的「允许项 `:194`」，只写「`buildOnlineComicPage` 新增行的 `spec.kind ==` 属合法且不匹配本 grep」；§8.7 保持硬删除。

### must-fix-3｜`44:314-318`、`:319`、`:372`、`:374` — MF-4 的调用面不可编译、仍漏一处站点、预期 diff 未同步

- **问题 1（不可编译）**：计划让 `main_favorites_page.dart:985-990`、`:1157`、`:1833-1835` 改调 `_showLocalFavoriteFeedback(...)`。该 helper 定义在 `local_favorites.dart`（`:274-279`），是**文件级私有函数**；`main_favorites_page.dart` 是独立 library（`:39 import 'local_favorites.dart';`，非 `part`），私有名跨库不可见 → 按计划写会编译失败。
- **问题 2（仍漏站点）**：`local_favorites.dart:907` 标签编辑对话框提交失败仍是 `ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(...)`（`:904-919`），对话框由 tile 长按菜单经 `App.globalContext` 打开（`:936-937`），即发生在**无 Scaffold 的收藏 tab**；它既不在 §4.1-3/§3.4:118 的 MF-4 清点里，也不属于 §7.1-2:372 声称的「回退」或「带 Scaffold 独立路由」剩余项 → 兜底 grep 会命中未清单站点。且该站点不能简单改 Overlay：`Navigator.pop(ctx)` 后对话框 route 的 Overlay host 随 route 销毁，需改用页面/State 的 feedback 通道。
- **问题 3（验收范围）**：§7.1-3:374 的 `git diff` 预期范围未列 `network_favorites_page.dart`、`favorite_group_actions.dart`，而 MF-4 方案 (A) 明确要改这两个文件 → §6.6「`git status --short` 只出现预期文件」自查会误报。
- **证据**：`main_favorites_page.dart:1-40`（独立 library + import）；`local_favorites.dart:274-279`、`:904-919`、`:936-937`；§7.1-2:372 的剩余项声明与实际 grep 命中（`local_favorites.dart` 内 `:506` 回退、`:907`、`:2119`）不符。
- **改法**：main_favorites_page 三处直接调公共 `showOperationFeedback(context, ..., kind: OperationFeedbackKind.localFavorite, status: ...)`（或把 helper 提为公共 `showLocalFavoriteFeedback` 并列入 §7.1-3）；把 `:907` 纳入 P0 清点（写入失败后用页面/State 的路由内 context 发 Overlay），或明确写进 §5「本轮不覆盖」并同步收窄 §1-3/§7.1-2 的兜底清零措辞；§7.1-3 的预期范围补 `network_favorites_page.dart`、`favorite_group_actions.dart`。

## 4. should-fix（不阻断）

1. **`44:481-497` 修订记录位置**：它被追加在 `## 执行结果回写`（`:451` 起）**之后**，使回写区不再是文末；执行 AI 按「文档末尾回写区」追加时会落在修订记录之后。建议把「修订记录」移到 `## 执行结果回写` 之前（或文首元数据后），保持回写区在文末。
2. **`44:299` 状态语义映射**：`_refreshAfterDelete`/`_copyTo` 等用「等」概括，未逐点列出哪些调用点传 `failed`/`partial`/`success`；建议至少把 `local_favorites.dart:1042`、`:1444`、`:1478`、`:1485`、`:1508`、`:1566`、`:1604`、`:1732`、`:1772-1786` 分类写死，避免执行 AI 各自发挥。
3. **`44:372` 的 grep 兜底措辞**：现在「剩余命中仅限回退与带 Scaffold 独立路由」在 must-fix-3 修好后才成立；建议同时写明「`local_favorites.dart:2119`（`_persistOrder`，收藏夹路由自带 Scaffold）属允许保留」并说明理由，减少执行期判断。
4. **`44:371` 允许项措辞**：与 must-fix-2 同源，修完后可只保留一句「`spec.kind ==` 的比较不属于 `comic.type` 判定，不列入本 grep」。

## 5. 是否引入回归（重点三项）

1. **MF-1 的 SnackBar 回退是否仍会让主 tab 串页**：**是（通道仍在）**。回退取根 messenger，语义与改造前相同；主 tab 无 Scaffold 时 debug 断言 / release 入队，已下载 tab 保活的 `Scaffold :751` 可再领走队列。需按 must-fix-1 改为「两宿主绑定 + null 静默」或加严格判据。另：本地搜索 `LocalFavoritesFolder` 路由本身有 Scaffold，回退在该路由**当前实现下能显示**（不算退化），所以 MF-1 的「不退化」目标只达成了一半。
2. **MF-2 的 grep 口径是否真的可满足**：**是**。`comic\.type\s*[!=]=\s*FavoriteType\.komiic` 只匹配 `comic.type` 三处（`:184` 随函数删除、`:236` 随分支删除、`:219-221` 改 `favoriteTypeEquals`），改完可 0 命中；`spec.kind` 不匹配该 pattern。遗留的是删除范围与「允许项 :194」文本矛盾（must-fix-2），不是 grep 本身。
3. **MF-4 方案 (A) 是否把 P2 混入 P0**：**否**。5 处都是 P0 S3 的「提示通道」改造（显示归属），不是文案/映射能力；`:1833-1835` 的汇总函数 `buildLocalFolderBatchUpdateSummary`（`main_favorites_page.dart:131-169`）不写死来源名，P1 的扩源文案只改 `local_favorites_update.dart:210-211` 与对话框，二者互不依赖。但 (A) 扩大了改动文件面，§7.1-3 未同步（must-fix-3-问题3）。

## 6. 独立核对

- 实读 44 修订段：`:130-204`、`:210-254`、`:240-339`、`:340-439`、`:470-497`、`:1-14`（元数据；状态仍「待执行」、最后修改时间 01:44 ✓）。
- 对照代码：`local_favorites.dart:235-246`、`:193-198`、`:183-221`、`:274-279`、`:497-512`、`:874-937`、`:1300-1332`、`:1638-1664`、`:2081-2095`、`:2301-2423`；`main_favorites_page.dart:1-45`、`:131-169`、`:985-990`、`:1157`、`:1785-1839`、`:2834-2857`、`:3019/3026/3037`；`foundation/app.dart:43-45`；`main.dart:596-598`；`test/local_favorite_update_info_test.dart:234-248`；SDK `material/scaffold.dart:314-322`。
- 抽验：`44:219-221`↔实读 `:219-221` 一致；`44:148/:194`↔实读存在但计划要删（文本矛盾）；`44:235-246`↔实读含通用分支（删除范围错误）；`44:116`↔实读 folder 路由结构一致；`44:355/382/409`↔实读 test:234-248 一致；`44:371`↔实读三处可消除、grep 可满足；`44:372`↔实读 `local_favorites.dart:907` 不在清单（漏）；`44:374`↔实读 diff 范围漏 2 文件；`44:481`↔回写区在 `:451-479` 之后（位置问题）。
- 范围/越界：除 MF-4 扩到 `network_favorites_page.dart`、`favorite_group_actions.dart`（仍在收藏 tab 主题内，不属越界）外，无新公共契约/默认值/构建配置改动；未与 41 产生文件重叠。

## 7. 是否可交

**否。** 3 条 must-fix 均为局部补丁（回退策略二选一、删除范围改一行级、helper 公开化 + 补 1 个站点 + 补 2 个 diff 文件），修完即可交；不需要再复审全文。

> 本复审未跑 flutter/dart/build/test/adb；未改 44、未改任何代码/测试、未 git 写、未派子代理。