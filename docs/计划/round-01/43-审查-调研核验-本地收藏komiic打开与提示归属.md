# 43 审查 调研核验：本地收藏 Komiic 打开与提示归属

状态: 已完成（参考、非执行）
审查时间: 2026-12-02 01:22
审查人: v2-verify-favorites（独立验证子代理，受 lead 委派；只读复核，未改任何代码）
被审对象: `docs\调研\本地收藏打开与提示归属\01-调研-本地收藏komiic打开失败与提示归属.md`（作者 r4-favorites-kom）
结论: **通过**
是否可交: **是**（三条根因链经独立复核成立，可直接作修复依据；下列 should-fix 为表述精度与覆盖补充，不阻塞）

---

## 0. 一句话裁决

被审调研的**三条根因链（点不开 / 提示串页 / 更多操作失效）全部在代码中得到独立复现**，无一处方向性错误；行号抽验 36 条中 34 条「一致」、2 条「轻微漂移」（不影响结论）。判 **通过**，可交。建议按 §4 的 6 条 should-fix 收口精度后再进入计划阶段。

---

## 1. 本次独立做法与边界

- 只读复核：读源码、测试、`docs/`、以及本机 Flutter SDK `E:\SDK\flutter_windows_3.38.5-stable\flutter\packages\flutter\lib\src\material\scaffold.dart`（确认 ScaffoldMessenger 真实语义）。
- **未**运行 `flutter` / `dart` / `build` / `test` / `adb`；**未**改任何源码；**未** git 写；**未**派子代理。
- 本机 PowerShell 仅用于只读列目录 / grep 与定位 SDK 源码（非构建、非测试），未产生任何写操作。
- 越界检查：**未**改动 01 调研，**未**改动 `lib/`，仅新建本审查文档。

---

## 2. 抽验表（实读行号，逐条判定）

> 状态定义：`一致`＝引用行号范围覆盖且内容吻合；`漂移`＝行号偏差但语义正确；`错误`＝内容对不上。

| # | 引用（作者） | 实读结果 | 状态 |
|---|---|---|---|
| 1 | `pages/favorites/local_favorites.dart:109-155` | `resolveOnlineTargetSpec` 实体 109-155，只有 jm/nhentai/pixiv/picacg/ehentai 五源；末尾 `:153-154` 注释+`return null` | 一致 |
| 2 | `…:158-165` | `buildOnlineComicPage` 159-164 仅 5 源，165 `return null` | 一致 |
| 3 | `…:183-198` | `_resolveLocalFavoriteBatchTarget` 183-191、`_buildLocalFavoriteBatchPage` 193-198（Komiic 专用桥接） | 一致（两个函数） |
| 4 | `…:236-244` | 实际 `:235-246`：`target is FavoriteOpenUnavailable && comic.type == FavoriteType.komiic` 分支，Komiic 判定在 `:236` | 一致（边界略宽） |
| 5 | `…:478-492` | `resolveOnlineTargetSpec==null` → 五源文案 `:486` 否则「其来源暂不支持在线打开」`:487`；`buildOnlineComicPage==null` 再 `:492` | 一致 |
| 6 | `…:497-512` | `_notify` 用 `App.globalContext`（`:504`）+ `ScaffoldMessenger.maybeOf(ctx)?.showSnackBar`（`:506`） | 一致 |
| 7 | `pages/main_page.dart:307-369` | `MainPage.build` 返回 `NaviPane`（`:309`），无 Scaffold | 一致 |
| 8 | `components/navigation_bar.dart:218-221` | 注释原文「主 tab 树里没有 Scaffold，`ScaffoldMessenger.showSnackBar` 会被静默丢弃…改用 OverlayEntry 轻提示」 | 一致 |
| 9 | `pages/download_page.dart:751` | `Widget page = Scaffold(`（:751），外层 `PopScope` :803-825 | 一致 |
| 10 | `foundation/local_favorites_comics.dart:14-27` | `_insertComic` 8-29；`:14 storageTypeKey = _preferredStorageTypeKey(comic.type.key)`；`:16` 唯一 insert into | 一致 |
| 11 | `foundation/local_favorites_update.dart:54-76` | `favoriteSourceKeyForType` 59-72 只认 0/1/2/6；`:54-58` 注释「komiic 无详情能力」已过时 | 一致 |
| 12 | `comic_source/built_in/komiic.dart:139-155` | `loadComicInfo` 139-151；`comicPageBuilder` 155；`idMatcher` 167 | 一致（139-155 覆盖 139-151/155） |
| 13 | `foundation/local_favorites.dart:55-65` | `_preferredCustomFavoriteSourceKey`：`8:'Komiic'`、`'Komiic'.hashCode:'Komiic'` | 一致 |
| 14 | `…:106-109` | `_preferredStorageTypeKey`：`sourceKey?.hashCode ?? type` | 一致 |
| 15 | `…:203-243` | `FavoriteType` 全集：0/1/2/3/4/6/7/8(Komiic)/9(Pixiv)，5 空位 | 一致 |
| 16 | `…:424-433` | `FavoriteItem.fromRow`：`type = FavoriteType(row["type"])`，**不归一** | 一致 |
| 17 | `pages/favorites/main_favorites_page.dart:2831-2936` | build = `PopScope → LayoutBuilder → Stack`（含 drawer/topbar 定位），无 Scaffold | 一致 |
| 18 | `…:2166-2224` | `_buildContent`：本地夹 → `ComicsPageView(...)`（2205-2214，**未传 onClick**） | 一致 |
| 19 | `local_favorites.dart:1965-2051` | `_buildGrid`（GridView，无 Scaffold）与 `build`（2030-2051，`BatchDownloadFeedbackBinding`），无 Scaffold | 一致 |
| 20 | `…:2305-2316` | `LocalFavoritesFolder.build`(2301-2312) → `_buildScaffold` → `return Scaffold(`(2315) | 一致 |
| 21 | `…:1048-1059` | `_handleTap`：先 `onTap`；否则 `settings[52]=='1'` 走 `_read()` 否则 `_openComic()` | 一致 |
| 22 | `…:1388-1514` | `_prepareLocalBatchComic`；`:1400-1405` 启用/登录门（文案「来源已停用」）；`:1503-1511` catch 内 `notify` | 一致 |
| 23 | `…:1530-1571` | `_downloadSelectedComics`；`:1566-1567` 汇总 notify | 一致 |
| 24 | `…:1638-1664` | `_updateSelectedComics`；`:1654-1657` `ScaffoldMessenger.of(context).showSnackBar` | 一致 |
| 25 | `…:1670-1686` | `_exportSelectedManifest` → push 导出配置页 | 一致 |
| 26 | `…:1793-1857` | `_buildSelectionBar`；更多按钮 `:1841-1846` 无 enabled；删除 `:1847-1851`；移动/复制 `:1827-1840` | 一致 |
| 27 | `…:1881-1941` | `_showMoreActionsPanel`；下载选中 `:1891-1892`、更新信息 `:1898`、导出清单 `:1905-1909`；锚点空早退 `:1928-1931` | 一致 |
| 28 | `pages/main_pane_host.dart:104-136` | `ExploreKeepAliveSwitcher` 保活槽位，无 Scaffold | 一致 |
| 29 | `foundation/app.dart:43-45` | `globalContext => navigatorKey.currentContext` | 一致 |
| 30 | `test/local_favorite_cover_open_test.dart:77-82` | 「无网络层的源一律不可用（U06）」含 `FavoriteType(8)` 断言 isNull（:81） | 一致 |
| 31 | `comic_source/comic_source.dart:124-125` | `builtIn = [picacg, jm, ehentai, nhentai, pixiv, komiic]`（6 个） | 一致 |
| 32 | `pages/image_favorites_open.dart:351-362` | Komiic 专门在线详情分支 `:354-363` | 一致 |
| 33 | SDK `material/scaffold.dart:314-322` | 断言实为 `:319-323`（`assert(_scaffolds.isNotEmpty, '…no descendant Scaffolds…')`） | **漂移**（约 5 行） |
| 34 | SDK `material/scaffold.dart:211-222` | `_register`：`_scaffolds.add`；`_isRoot` 且 `_snackBars.isNotEmpty → _updateSnackBar()` | 一致 |
| 35 | `foundation/batch_download_session.dart:127-133` | `isPreparing`(127-128)、`selectedCount => _items.length`(133) | 一致 |
| 36 | `foundation/local_favorites.dart:147-200` | `_buildFavoriteDownloadIdCandidates`：Komiic(8/hash) 落 default → `_addCustomFavoriteCandidates` | 一致 |

**汇总：一致 34、漂移 1（#33）、错误 0**。另 `komiic.dart:139-155` 建议改写为「139-151 / 155 / 167」更精确（#12 语义仍正确）。

---

## 3. 三条根因链复推（独立结论）

### 链 1 · 点不开（S1）
`LocalFavoriteTile._handleTap`（`local_favorites.dart:1049-1059`）→ `settings[52]` 决定 `_read()/_openComic()` → `OpenFavoriteComicHelper.open/read`（`:515-592`）→ `resolveOpenTarget`（`:447-495`）：
1. 本地 `_resolveDownloadedItem`（`:419-441`）；
2. `custom_` 声明式源循环（`:453-477`）；
3. `resolveOnlineTargetSpec(comic.target, comic.type)`（`:478`）。

Komiic 返回 null 的原因（三层，**都是可证的**）：
- `resolveOnlineTargetSpec`（`:109-155`）**没有** Komiic 分支，落到 `:153-154 return null`；
- `buildOnlineComicPage`（`:158-165`）**也只登记 5 源**；
- **更隐蔽**：用户条目从 DB 读回时 `comic.type` 是 `FavoriteType('Komiic'.hashCode)`（见链 3），即便加 key=8 分支也仍不匹配。
→ `open`/`read` 对 `FavoriteOpenUnavailable` **只调 `_notify(reason)`**（`:556-557` / `:586-587`），不跳页。**结论成立**。

缺的环节：不是缺页面/网络/ID（`komiic.dart` 有 `comicPageBuilder:155`、`loadComicInfo:139-151`、`idMatcher:167`；`KomiicComicPageV2` 构造入参就是裸 id），而是 **`resolveOnlineTargetSpec` / `buildOnlineComicPage` 未登记 + 运行期 type 是 hash**。

### 链 2 · 提示串页（S3）
- 收藏 tab 无 Scaffold：`MainPage.build→NaviPane`（`main_page.dart:307-369`，`NaviPane.build` 为 `Stack`，内容 `Material(child: pageBuilder(...))`）→ `MainPaneHost`（无 Scaffold）→ `MainFavoritesPage.build`（`PopScope→LayoutBuilder→Stack`）→ `ComicsPageView`（无 Scaffold）。**独立确认属实**。
- `_notify` 用 `App.globalContext`（= `navigatorKey.currentContext`，`MaterialApp` 于 `main.dart:592-658` 未传 `scaffoldMessengerKey`）→ 拿到的是 **MaterialApp 级根 messenger**（在 Navigator 之上）。
- 根 messenger 语义：**在所有已注册 Scaffold 上显示；注册晚的 Scaffold 会把队列里的 SnackBar 领走**（SDK `scaffold.dart:211-222`）。收藏 tab 无承载者 → 落不到收藏页；随后的 `DownloadPage`（`download_page.dart:751`）注册时把队列领走 → 显示在已下载页。**结论成立**。

**第二种解释（用户点击时已在已下载页）**：不支持。判别证据：① 截图 1/2 明示操作发生在收藏页（有 Komiic 条目、多选「已选择 1 个项目」）；② 该文案 `:487` 只可能由 `resolveOpenTarget` 的收藏/历史/图片收藏链路发出，`DownloadPage` 自身点击不产生此串；③ 已下载页无收藏条目可点。故 A（归属错误）为根因，B 排除。

**但需补一条时序约束（见 should-fix S1/S5）**：SDK 中 SnackBar 的 `duration` 计时是在 **messenger 层 `build` 里启动的**（`scaffold.dart:611-630`：`route==null` 即 messenger 在 Navigator 之上时成立，`_snackBarController.isCompleted && _snackBarTimer==null` 起 `Timer(snackBar.duration)`）。即动画（~300ms）完成后约 **4 秒**就会 `hideCurrentSnackBar(timeout)` 把该 SnackBar 移出队列——**即便从未在任何 Scaffold 上显示过**。因此「提示出现在已下载页」要求用户**在点击后约 4 秒内打开已下载页**（作者 §7.3 已以【推断】标注，方向正确）。

### 链 3 · 更多操作（S2）
- 面板可开：`_buildSelectionBar` 的「更多」按钮 `:1841-1846` 无 enabled；`_showMoreActionsPanel` 仅锚点空早退。**面板可开属实**。
- **持久化 type = `'Komiic'.hashCode`**：写入 `KomiicComicPageV2.onFavorite` 构造 `type: FavoriteType.komiic`（`komiic_comic_page_v2.dart:299-306`，target=裸 id）→ `_insertComic` 用 `_preferredStorageTypeKey(8)`（`local_favorites_comics.dart:14`）→ `_preferredCustomFavoriteSourceKey(8)='Komiic'`（`:55-65`）→ `'Komiic'.hashCode`（`:106-109`）；读回 `fromRow` 不归一（`:424-433`）。`history_open.dart:188-189` 的项目注释也直言「Komiic 还是 hashCode」——**旁证**。故页面层 `comic.type == FavoriteType.komiic` 对持久化条目恒 false（`:184`、`:236`）。
- 三项真实结果：
  - **下载选中**：`_prepareLocalBatchComic→_loadLocalFavoriteBatchDownloadPlan`。Komiic 无本地下载 → `resolveOpenTarget` 得 `FavoriteOpenUnavailable`；本应走 `:235-244` Komiic 桥接，但条件 `comic.type == FavoriteType.komiic`（`:236`）对 hash 为 false → 落到 `:245-246` 抛 `_LocalFavoriteBatchDownloadSkip(reason)`。准备失败记 failed（`batch_download_session.dart:387-391`），本页 catch `notify`（`:1503-1511`，丢失）；`selectedCount` 仍=条目数（`:133`）、`isPreparing` 回落 false → 按钮重新可点（`:1891-1892`）；再点 `enqueueAll` 对 failed 项直接产失败结果（`:291-293`），汇总 notify（`:1566-1567`，丢失）。**失败表现＝无章节选择、无可见提示**。第二层：即便 type 修正，`:1400-1405` 的 `requiresLogin && !isLoggedIn` 未登录仍抛「来源已停用」（Komiic `requiresLogin` 默认 true）。**成立**。
  - **更新信息**：`favoriteSourceKeyForType`（`local_favorites_update.dart:59-72`）只 0/1/2/6 → Komiic/Pixiv 落 `default:null` → `unsupported++`（`:136-141`）；对话框/汇总文案写死四源。提示用 `ScaffoldMessenger.of(context)`（`:1654-1657`），与根 messenger 同一、同样落不到收藏页。**失败表现＝「都不支持」且汇总提示可能不可见**。成立。
  - **导出清单**：`buildLocalFavoriteExportRequests` 不解析在线 ID、不发网络请求，Komiic 元数据齐全 → **可用**。
  - 删除/移动/复制：与来源无关，代码路径 source-agnostic，**可用**（属推断，见 S6）。

---

## 4. should-fix（建议订正，非阻塞；0 条 must-fix）

> 经复核：**无阻塞性 must-fix**——三条根因链与修复方向均成立。以下为表述精度 / 行号 / 覆盖的订正建议。

- **S1｜`01-调研…:§7.2`（引 SDK `scaffold.dart:314-322`，实为 `:319-323`）** — 问题：「debug 下 showSnackBar 断言直接抛错 → 提示根本不入队」被写成无条件事实；实为**仅当根 messenger 的 `_scaffolds` 为空**才成立。证据：`showSnackBar` 断言 `:319-323`；`_register` `:211-222`；而用户截图证明提示确在已下载页出现，反推「点击时要么非 debug、要么已有别的 Scaffold 注册」。改法：该条改为条件式，并把「点击时 `_scaffolds` 是否为空 / 构建模式」并入未确认项。
- **S2｜`§7.5` / `§8.1`** — 问题：只把 AI tab、服务信息页列为「其它可能 Scaffold」，**未核主 tab 的「我」页 / 「探索」页**。证据：`me_page.dart`、`explore/explore_page.dart` 均**不构造 Scaffold**（仅 `ScaffoldMessenger.of(...).showSnackBar` 调用）——这既**更强地佐证「主 tab 树无 Scaffold」**，也说明这两页若从 tab 根直接 showSnackBar 亦踩同一缺陷。改法：补一句实测结论。
- **S3｜`§3.3` / `§9 方向 d`** — 问题：direction d 把 hashCode 持久化当作待查「更深 bug」。补充结论（已澄清）：Dart `String.hashCode` 对**同一构建/同一 SDK 稳定，跨重启不变**；真正风险是**跨 SDK 版本、跨平台（VM vs dart2js）可能不同，以及哈希碰撞**。故「重启后 hashCode 变」不成立，隐患在于把 hashCode 当持久键的脆弱性。改法：direction d 前提句按此更正。
- **S4｜`komiic.dart:139-155`** — 建议改为「`139-151`（loadComicInfo）/ `155`（comicPageBuilder）/ `167`（idMatcher）」，避免读者以为整段到 155 都是 loadComicInfo。
- **S5｜`§7.2` / `§7.3`** — 建议补入 SDK `scaffold.dart:611-630` 的计时机制（SnackBar 动画完成后在 messenger 层起 4s 计时，无 Scaffold 也会超时移除），据此可解释「必须约 4 秒内打开已下载页才看到」，把 §7.3 的「4 秒内」从纯粹推断升为可解释；同时提示：若真机很晚仍能看到，需复查（对应 U4）。
- **S6｜`§6.2` / `§6.6` 表** — 「删除 / 移动 / 复制 可用」未逐条追到执行体，属推断；建议与「导出可用（事实）」区分标注，避免全部读成【事实】。

---

## 5. 反例 / 遗漏回应

1. **若该 Komiic 收藏有本地下载，点击是否正常？** —— **仍大概率失败**。Komiic 下载 id 统一为 `komiic{id}`（小写无连字符，`komiic_comic_page_v2.dart:280-281`、`online_download_manager.dart:213-217`），而 `candidateDownloadIds()` 对 Komiic 走 `default` 分支只生成 `target`、`Komiic-<target>`、`copy_manga-<target>`、`ikmmh-<target>`、`baozi-<target>`（`local_favorites.dart:147-200`、`:137-145`），**不含 `komiic<id>`** → 本地命中不到 → 仍落 `FavoriteOpenUnavailable`。属「第二种失败情形」，作者 §5.2 已以【推断】指出，本次核实为**代码可证**。
2. **其它非五大内置源是否同源？** —— hitomi / htManga / copyManga 在 `FavoriteType` 有 key 但 `builtIn` 无在线源 → 「来源暂不支持在线打开」成立；声明式 `custom_` 源另走 `:453-477`，失败提示同样落根 messenger（提示问题同链 2）。**一致**。
3. **是否存在第二处拦截 Komiic 打开？** —— 卡片点击唯一入口 `_handleTap`，`open`/`read` 两条路都汇到 `resolveOpenTarget`；长按菜单 `openMenu` 亦走同一 helper。图片收藏（`image_favorites_open.dart:351-362`）与历史（`history_open.dart:226-245` 统一 `comicPageBuilder`）**各自已有 Komiic 打开链路，不受本缺陷影响**。**无第二处拦截**。

---

## 6. 修复方向评判（must-fix / should-fix 判定）

| 方向 | 可行性 | 风险/缺口 | 判定 |
|---|---|---|---|
| a) 补 Komiic 在线打开映射 | 可行，数据足够（target 裸 id，历史形态带前缀需归一） | **必须同时处理 hash type**（否则加 key=8 分支对持久化条目仍失效）；旧单测 `test:77-82` 需同步改；非法 id 需网络前拦截 | **must-fix（方向正确）** |
| b) 提示归属修到当前页 | 可行 | 4 个候选里「仅设 scaffoldMessengerKey」**无效**（问题是没有 Scaffold 承载，不是拿不到 messenger）；建议优先复用项目已有 `operation_feedback.dart` 的 Overlay 轻提示（`navigation_bar.dart:218-221` 已同因改用） | **must-fix（方向正确）** |
| c) 更多操作三项映射补齐 | 可行 | 「下载选中」恢复依赖 a + 方向 d（type 口径）；「更新信息」需补 `favoriteSourceKeyForType` 的 8/hash→`komiic`、9→`pixiv` 及文案；须先有 b 否则失败仍不可见 | **must-fix（方向正确，依赖 a/b/d）** |
| d) `FavoriteType` 持久化 hashCode | 是**真隐患**，但**「重启后变」不成立**（同构建稳定） | 真风险＝跨 SDK 版本/跨平台/碰撞；且 `pages` 层用 `== FavoriteType.komiic` 而 `foundation` 有 `_equivalentFavoriteTypeKeys`（`:75-93`，私有、跨库不可调）口径不一致。建议提供公开等价判定或读入归一 | **should-fix（架构级，建议本轮一并收敛；至少 a 修复必须绕开该坑）** |
| e) 更新信息补 Komiic/Pixiv | 可行（两源均有 loadComicInfo） | 依赖 d 的 type 口径；需登录/网络 | **should-fix** |

> 关键提醒 lead：**方向 a 若不先处理 hash type，会「改了却仍然点不开」**——这是本调研最有价值的发现（C5/§3.3），务请在计划中显式写成第一步。

---

## 7. 确认 / 未确认分界

**代码可证（已复核）**
- Komiic 未登记 `resolveOnlineTargetSpec`/`buildOnlineComicPage`（`local_favorites.dart:109-165`）。
- 收藏 tab 子树无 Scaffold（`NaviPane→MainPaneHost→MainFavoritesPage→ComicsPageView` 全链；Me/Explore 页亦不建 Scaffold）。
- `_notify` 走根 messenger（`app.dart:43-45` + `main.dart:592-658` 无 `scaffoldMessengerKey`）。
- Komiic 收藏落库 type=`'Komiic'.hashCode`（写读链 + `history_open.dart:188-189` 旁证），故 `== FavoriteType.komiic` 失效。
- 「更新信息」仅 4 源映射、漏 Komiic/Pixiv（`local_favorites_update.dart:59-72`）。
- 「下载选中」绕过 Komiic 桥接分支（`local_favorites.dart:236` vs hash type）。
- 已下载 Komiic 候选不含 `komiic<id>`（`local_favorites.dart:147-200` + `online_download_manager.dart:213-217`）。

**必须真机确认（代码不能定）**
- 设备 DB 里 Komiic 行实际 `type`（8 还是 hash）——虽写入必为 hash，但旧库导入可能为 8。
- 该批条目是否有本地下载（决定「本地优先」是否也失败）。
- 构建模式（debug/profile——决定「断言抛错」还是「排队后串到已下载」）与点击时的登录态。
- 三张截图是否同一次连续复现、点击到切「已下载」的时间间隔（决定 4 秒窗口是否成立）。

---

## 8. 是否可交

**是。** 被审调研方向正确、证据链完整，可直接作为修复计划的依据。建议在进入 `43-计划-*` 前按 §4 的 S1–S6 做一次精度订正（尤其 S1 的 debug 条件化、S3 的 hashCode 结论、以及「方向 a 必须先处理 hash type」的显式化）。
