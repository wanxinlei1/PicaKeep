状态: 持续中（§0–§9 已于 2026-12-02 验收通过；§10「源打开候选链与双向降级」2026-12-11 新增，实现中）
类型: 计划
创建时间: 2026-12-02 01:40
最后修改时间: 2026-12-11 12:50
来源/作者: 写计划子代理（p2-write-plan-favorites，受 lead 委派）
关联计划: 调研 `docs/调研/本地收藏打开与提示归属/01-调研-本地收藏komiic打开失败与提示归属.md`（作者 r4-favorites-kom）；独立复核 `docs/计划/round-01/43-审查-调研核验-本地收藏komiic打开与提示归属.md`（结论「通过」，含 6 条 should-fix）。本计划为「修复」性质，按项目轮次编号取 44。
涵盖: 本地收藏页（收藏 tab → 夹内容）中 Komiic 条目的三个子现象：S1 点按/阅读打不开；S2 多选「更多操作」中「下载选中」失效、「更新信息」显示不支持；S3 失败提示不显示在收藏页而串到「已下载」页。修复范围含：**统一持久化 type 与运行期 type 的等价判定**（Komiic 落库为 `'Komiic'.hashCode` 而非 8）、为 Komiic 补在线打开映射（`resolveOnlineTargetSpec`/`buildOnlineComicPage` → `KomiicComicPageV2`）、失败提示改走项目既有 Overlay 轻提示（`operation_feedback.dart`，脱离无 Scaffold 的 SnackBar 通道）、「更新信息」源映射补 Komiic/Pixiv、`candidateDownloadIds()` 补 `komiic<id>` 候选，以及配套既有测试契约更新、新增测试、文档与待办同步。**不含**：新增页面或模块、改动收藏库读入归一（`fromRow`）、给主 tab 加常驻 Scaffold、改动 settings/网络/数据库 schema、修复阅读器与本主题无关的其它能力。
编号说明: `docs/计划/round-01/` 现有最大编号为 43（`43-审查-调研核验-本地收藏komiic打开与提示归属.md`）。44 未被占用，本计划取 44；按 `AGENTS.md`「编号 = 主题」，后续同主题修改追加到本文对应章节，不新开编号。
执行口径: 以「Komiic 收藏点按/阅读进入 `KomiicComicPageV2`；多选「下载选中」在已登录且源启用时进入章节选择、「更新信息」对 Komiic/Pixiv 变可用、失败原因显示在当前页而非已下载页；页面层不再直接 `comic.type == FavoriteType.komiic`；`flutter analyze` 触碰文件 0 新增 issue 且定向测试全绿」为完成口径。

# 44 · 本地收藏 Komiic 打开失败、多选「更多操作」失效与提示归属修复

**性质：计划**（本地收藏入口三处断点修复；本计划不执行，只描述执行 AI 要做的改动）。

## 0. 结论摘要

1. **三个子现象同源，不需要三个独立 bug 解释**：S1「点不开」与 S3「提示串页」是同一根因链的两段，S2「更多操作不可用」是在这条链上再叠两个漏点（Komiic 类型判定绕过、源映射未同步）。证据见 §3。
2. **S1 根因**：`resolveOnlineTargetSpec`（`lib/pages/favorites/local_favorites.dart:109-155`）与 `buildOnlineComicPage`（`:158-165`）只登记 jm/nhentai/pixiv/picacg/ehentai 五源，**没有 Komiic**，收藏点按只落 `FavoriteOpenUnavailable`（`:478-492`），既不跳页。
3. **S1 的隐藏前置（最关键发现）**：由本应用写入的 Komiic 收藏，落库 `type` 是 `'Komiic'.hashCode` 而**不是 8**（写入链 `local_favorites_comics.dart:14` → `local_favorites.dart:55-65`/`:106-109`；读回 `fromRow` 不归一 `:424-433`）。因此**方向 a 的第一步必须先统一类型判定**，否则补了 key=8 分支对持久化条目仍恒为 false。`FavoriteType ==` 是按 `key` 比较（`local_favorites.dart:238-239`），`FavoriteType('Komiic'.hashCode)` 与 `FavoriteType(8)` 不相等。此裁决写入 §4.1-1、§6.2。
4. **S3 根因**：收藏 tab 组件树（`NaviPane→MainPaneHost→MainFavoritesPage→ComicsPageView`）**没有 Scaffold**；`_notify`（`:497-512`，方法体 `:503-509`）走 `App.globalContext`（`foundation/app.dart:43-45`，即 `navigatorKey.currentContext`）的**根 ScaffoldMessenger**；根 messenger 只把 SnackBar 挂到已注册的 `Scaffold` 上，收藏 tab 无承载者 → 显示不到；`DownloadPage` 的 `Scaffold`（`pages/download_page.dart:751`）注册时把队列里的 SnackBar 领走（SDK `scaffold.dart:211-222`）→ 显示在已下载页。
5. **S2 根因**：「更多操作」面板本身可开（按钮无 enabled 条件 `:1841-1846`、面板仅锚点空早退 `:1928-1931`）。「下载选中」失效：选中即准备 `_prepareLocalBatchComic`（`:1388-1514`）→ 本应走 Komiic 专用桥接 `:235-244`，但条件 `comic.type == FavoriteType.komiic`（`:236`）对 hash type 恒 false → 落 `:245-246` 抛 skip；失败汇总又走丢失通道（`:1503-1511`、`:1566-1567`）。「更新信息」：`favoriteSourceKeyForType` 只认 0/1/2/6（`foundation/local_favorites_update.dart:59-72`），漏 Komiic(8/hash) 与 Pixiv(9)。「导出清单」可用。
6. **方向裁决（五条，必须照做）**：
   - **a 第一步＝统一类型判定**：在 `foundation/local_favorites.dart` 提供**公开**的类型等价判定（复用既有私有 `_equivalentFavoriteTypeKeys :75-93` 口径），页面层统一改用；**不改读入归一 `fromRow`**（理由见 §4.1-1）。
   - **b 复用项目既有 Overlay 轻提示**：`operation_feedback.dart:57-65`（`navigation_bar.dart:218-221` 已因同一原因改用 OverlayEntry）。**不用**「给主 tab 加常驻 Scaffold」方案，**也不只设** `scaffoldMessengerKey`（无效——问题是没有 Scaffold 承载）。给出 `_notify` 与 `:1654-1657` 两处统一改法（§6.3）。
   - **c/e**：`favoriteSourceKeyForType` 补 `8`+hash → `'komiic'`、`9` → `'pixiv'`，同步对话框与汇总文案；「下载选中」依赖 a + 类型判定；`candidateDownloadIds()` 补 `komiic<id>` 候选（幂等、不误伤其它源）。
   - **d（hash type 治理）**：本轮至少做到「页面层不再直接 `comic.type == FavoriteType.komiic`」；是否做读入归一写成决策（**不做**）与理由；跨 SDK/跨平台/哈希碰撞风险写入 §8。
   - **P0/P1/P2**：P0 = S1 打开 + S3 提示归属 + type 等价判定；P1 = S2 三项映射（下载选中 / 更新信息）；P2 = 文档与待办同步。
7. **既有测试契约必须同步**：`test/local_favorite_cover_open_test.dart:77-82` 现断言 `resolveOnlineTargetSpec('123', FavoriteType(8))` 为 null；修复后改为断言 Komiic 数字 target resolve 出 `OnlineTargetSpec(kind=FavoriteType.komiic)`，并单列非法 id 仍为 null。

## 1. 任务目标

1. **S1**：收藏 tab 的 Komiic 条目点按（设置 52 关）与「点击即读」（设置 52 开）都能进入在线详情页 `KomiicComicPageV2`；与图片收藏、历史记录里同源条目的打开行为一致。
2. **S2**：多选选中 Komiic 后，「下载选中」在已登录且源启用时进入章节选择器，未登录时给出可读原因（不再是「来源已停用」的误导文案）；「更新信息」对 Komiic/Pixiv 变可用（两源均已实现 `loadComicInfo`）；「导出清单」保持可用。
3. **S3**：本次清点覆盖的失败/降级提示显示在触发它的收藏页（或当前页），不再串到「已下载」页；收藏 tab 上复用 `notify` 的其它操作（复制/移动/批量下载/删除/取消收藏等）提示一并恢复可见。覆盖口径＝`_notify` 全链路 + 收藏 tab 内夹级复制/删除/更新等 `ScaffoldMessenger` 站点（§6.3-2b、§6.3-7），执行期以 `rg "ScaffoldMessenger" lib/pages/favorites` 兜底清零（见 §7.1-2 MF-4）。
4. **类型口径**：页面层不再直接写 `comic.type == FavoriteType.komiic`；统一改用公开的等价判定，持久化 hash 与 key=8 视为同一来源。
5. **本地优先**：已下载的 Komiic 收藏（下载记录 id 为 `komiic<id>`）点击时能命中本地、直接进本地详情。
6. **回归**：JM/NH/Picacg/EH/Pixiv 收藏的打开与提示行为不变；收藏去重/复制/移动/导入导出/服务端 API 的 int type 契约不被破坏。
7. **可复跑验收**：静态、单元/widget 测试、真机项齐备（§7）。

## 2. 当前理解的用户意图

### 2.1 用户原话（逐字保留，不得改写）

> 「有新的问题发现本地收藏的kom源没有办法点开多选操作的更多操作也随之不可用。点击的提示没有提示，提示到别的地方去了 提示到已下载去了。」

### 2.2 需求拆解（本计划口径，S1/S2/S3）

| 编号 | 用户表述 | 收敛后的技术问题 |
|---|---|---|
| **S1** | 「本地收藏的kom源没有办法点开」 | 在收藏 tab 的夹内容里点按/阅读（取决于设置 52 档）一个 Komiic 条目，不进入任何页面。根因：打开解析器未登记 Komiic + 运行期 type 是 hash（§3）。 |
| **S2** | 「多选操作的更多操作也随之不可用」 | 长按进入多选并选中该 Komiic 条目后，「更多操作」的「下载选中」失败且无可见提示、「更新信息」显示不支持；「导出清单」可用。 |
| **S3** | 「点击的提示没有提示，提示到别的地方去了 提示到已下载去了」 | S1 产生的失败提示没有显示在收藏页，而是显示在「已下载」页。根因：收藏 tab 无 Scaffold + `_notify` 走根 messenger + 后注册的 DownloadPage Scaffold 领走队列。 |

- 用户不是在报「Komiic 源坏了」：Komiic 在线详情页、下载实现都在，图片收藏与历史记录里同源条目也能打开（§3.4）。用户报的是**收藏这个入口**的三处断点。
- 需求应拆成三条可独立验收的行为：① Komiic 收藏能进在线详情页；② 多选 Komiic 时「更多操作」每一项要么给出可见结果、要么给出可见原因；③ 任何失败提示必须出现在触发它的那一页。

## 3. 事实基线（本计划落笔前实读复核，`文件:行号`）

> 行号均为本次实际读取所得（当前工作树）。§3 只列支撑各子现象与改法的事实，不含推断；推断标注在相应处。

### 3.1 打开链路（S1）

| 事实 | 锚点 |
|---|---|
| 卡片点击回调 `_handleTap`：先问外部 `onTap`（多选态切换并 return true；非多选态 `widget.onClick` 未接线 → false），再按 `settings[52]` 走 `_read()` 或 `_openComic()` | `lib/pages/favorites/local_favorites.dart:1049-1059` |
| 两条路都进 `OpenFavoriteComicHelper.open/read`，内部调 `resolveOpenTarget`（本地 `_resolveDownloadedItem` → `custom_` 声明式源循环 → `resolveOnlineTargetSpec`） | `:515-592`、`:447-495`、`:419-441`、`:453-477`、`:478` |
| `resolveOnlineTargetSpec` 仅登记 jm/nhentai/pixiv/picacg/ehentai；末尾注释「hitomi / htmanga / copyManga / komiic / 自定义源：项目内无网络层」并 `return null` | `:109-155`（`:112-152` 五源，`:153-154` return null） |
| `buildOnlineComicPage` 仅 5 源，Komiic 落 `return null` | `:158-165` |
| 为 null 或 page 为 null → `FavoriteOpenUnavailable`；失败文案 `:486`（五源）/`:487`（其余「其来源暂不支持在线打开」）/`:492` | `:478-493` |
| `open`/`read` 对 `FavoriteOpenUnavailable` 只调 `_notify(reason)`，不跳页、无对话框 | `:556-557`、`:586-587` |
| `open` 有 Pixiv 专特分支（`PixivDetailSession`），Komiic 无对应分支 | `:522-549` |

### 3.2 类型与持久化（S1 隐藏前置、S2 根因）

| 事实 | 锚点 |
|---|---|
| `FavoriteType` 取值 0/1/2/3/4/6/7/8(Komiic)/9(Pixiv)，5 空位；`==`/`hashCode` 均按 `key` | `lib/foundation/local_favorites.dart:203-243`（`komiic => const FavoriteType(8)` :215、`pixiv => const FavoriteType(9)` :221、`==` :238-239） |
| `_preferredCustomFavoriteSourceKey`：`7:'copy_manga'`、`8:'Komiic'`、`'Komiic'.hashCode:'Komiic'` 等 | `:55-65` |
| `_preferredStorageTypeKey(type)`：源 key 存在则换成 `sourceKey.hashCode`，否则原 `type` | `:106-109` |
| `_equivalentFavoriteTypeKeys(type)`（私有，供查询层等价）：对 Komiic 8/hash 双向展开、Pixiv 9/hash 展开、legacy key 兜底 | `:75-93` |
| `_canonicalFavoriteTypeIdentity(type)`（私有，字符串身份，供去重） | `:95-104` |
| 写库时 `storageTypeKey = _preferredStorageTypeKey(comic.type.key)` 后 insert（唯一普通插入路径） | `lib/foundation/local_favorites_comics.dart:14`、`:8-29`（insert `:15-17`） |
| 读回 `FavoriteType.fromRow`：`type = FavoriteType(row["type"])`，**不归一** | `lib/foundation/local_favorites.dart:424-433`；`fromJson` :415-422 同 |
| `_buildFavoriteDownloadIdCandidates(target, type)`：switch 用**原始** `type`（Komiic 8/hash 落 default → `_addCustomFavoriteCandidates`，只生成 `<sourceKey>-<target>` 等，**不含 `komiic<id>`**） | `:147-200`（default `:194-197`；`_addCustomFavoriteCandidates` `:137-145`） |
| `candidateDownloadIds() => _buildFavoriteDownloadIdCandidates(target, type.key)` | `:402-403` |
| Komiic 下载记录 id 为 `komiic{id}`（小写前缀、无连字符） | `lib/foundation/online_download_manager.dart:213-217`（`case 'Komiic': return 'komiic${_komiicInfo!.id}'`） |

### 3.3 多选「更多操作」（S2）

| 事实 | 锚点 |
|---|---|
| 进入多选：`_enterDownloadSelectionMode` 选中并立刻 `_prepareLocalBatchComic` | `lib/pages/favorites/local_favorites.dart:1357-1365` |
| 准备 `_prepareLocalBatchComic`：`_loadLocalFavoriteBatchDownloadPlan` 后检查 `source.isEnabled` 与 `source.requiresLogin && !source.isLoggedIn`，不满足抛 `_LocalFavoriteBatchDownloadSkip('来源已停用，无法下载')` | `:1388-1514`（登录门 `:1400-1405`） |
| 准备失败 catch 内 `OpenFavoriteComicHelper.notify('${comic.name}：$message')` | `:1503-1511` |
| `_resolveLocalFavoriteBatchTarget`：`comic.type == FavoriteType.komiic` 时剥 `Komiic-` 前缀并造 `OnlineTargetSpec`，否则 `resolveOnlineTargetSpec` | `:183-191`（判定 `:184`） |
| `_loadLocalFavoriteBatchDownloadPlan`：Komiic 桥接分支条件 `target is FavoriteOpenUnavailable && comic.type == FavoriteType.komiic`（`:236`），否则 `else if (target is FavoriteOpenUnavailable)` 抛 skip（`:245-246`） | `:211-367`（`:235-246`） |
| 「更多操作」按钮无 enabled 条件；删除仅在 0 选中禁用；移动/复制仅 `_placing` 禁用 | `:1841-1846`、`:1847-1851`、`:1827-1840` |
| 面板 `_showMoreActionsPanel`：下载选中 `selectedCount>0 && !isPreparing`（`:1891-1892`）、更新信息 `_selectedNum>0`（`:1898`）、导出清单 `_selectedNum>0 && !isPreparing`（`:1905-1909`）；锚点空早退 `:1928-1931` | `:1881-1941` |
| `_downloadSelectedComics` 汇总 `notify`（成功/失败/重复） | `:1530-1571`（`:1566-1567`） |
| `_updateSelectedComics`：结果汇总用 `ScaffoldMessenger.of(context).showSnackBar(...)` | `:1638-1664`（`:1654-1657`） |
| `_exportSelectedManifest` 仅构清单、不解析在线 ID | `:1670-1686` |
| session：`isPreparing`、`selectedCount => _items.length`（条目数非可用数）；`enqueueAll` 对 failed 项直接产失败结果 | `lib/foundation/batch_download_session.dart:127-128`、`:133`、`:291-293` |

### 3.4 提示归属（S3）与影响面

| 事实 | 锚点 |
|---|---|
| `_notify(String message)`：取 `App.globalContext`，`ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(...)`（注释错误假设「同一 messenger ⇒ 显示在当前页」） | `lib/pages/favorites/local_favorites.dart:497-512`（方法体 `:503-509`） |
| `App.globalContext => navigatorKey.currentContext`；`MaterialApp` 未传 `scaffoldMessengerKey` | `lib/foundation/app.dart:43-45`；`lib/main.dart:592-658` |
| 收藏 tab 无 Scaffold：`MainPage.build → NaviPane`（无 Scaffold）→ `MainPaneHost`（保活槽，无 Scaffold）→ `MainFavoritesPage.build`（`PopScope→LayoutBuilder→Stack`，无 Scaffold）→ `ComicsPageView.build`（`BatchDownloadFeedbackBinding`，无 Scaffold） | `lib/pages/main_page.dart:307-369`；`lib/pages/main_pane_host.dart:104-136`；`lib/pages/favorites/main_favorites_page.dart:2834-2936`；`lib/pages/favorites/local_favorites.dart:2030-2050` |
| 已下载页有 Scaffold：`Widget page = Scaffold(` | `lib/pages/download_page.dart:751` |
| 项目自己记录过同一结论并改用 OverlayEntry 轻提示 | `lib/components/navigation_bar.dart:218-221` |
| Overlay 轻提示公开入口：`showOperationFeedback(BuildContext, String, {kind, status, ...})`；内部 `Overlay.of(context, rootOverlay: ...)` | `lib/components/operation_feedback.dart:57-65`、`:39-55`（`:48`） |
| SDK：`Overlay.maybeOf` 经 `_RenderTheaterMarker`（InheritedWidget）沿**祖先链**查找；根 `Navigator` 自身的 Overlay 是其**子**节点而非祖先，故 `App.globalContext` 取不到 Overlay | SDK `widgets/overlay.dart:610-615`、`:2226-2250` |
| `_notify` 被收藏 tab 大量复用（复制/批量下载/移动复制/取消收藏/复制全部等），这些提示在收藏 tab 上全走同一不可显示通道 | `local_favorites.dart` 内 `notify` 多处（如 `:769`、`:1042`、`:1444/1478/1485`、`:1508`、`:1566`、`:1732`、`:1772-1789`） |
| 例外（**不是同一组件**）：本地搜索进入的 `LocalFavoritesFolder`（`local_favorites.dart:2301-2312`）**自建** `Scaffold`（`:2314-2315`）+ 自建 `GridView`（`:2378-2408`）+ `LocalFavoriteTile`（`:2423`），**不渲染 `ComicsPageView`**；`ComicsPageView` 定义在 `local_favorites.dart:1236`、**唯一构造点是 `main_favorites_page.dart:2208`**。该路由因自带 Scaffold，`ScaffoldMessenger` 提示原本就能显示——改造后必须保证不退化（见 MF-1） | `local_favorites.dart:2301-2312`、`:2314-2315`、`:2378-2408`、`:2423`、`:1236`；`main_favorites_page.dart:2208` |
| 远程库 tile `_RemoteFavoriteTile._open` 用 tile 自身 context `ScaffoldMessenger.of(context)`（3 处：`:3019`、`:3026`、`:3037`）——该 tile 也在收藏 tab（无 Scaffold），同缺陷；注释在 `:3034-3035` 声称「tile 有 Scaffold 祖先」，在收藏 tab 不成立 | `main_favorites_page.dart:3019`、`:3026`、`:3037`、`:3034-3035` |
| 同一无 Scaffold 收藏 tab 内**还有多处以 `ScaffoldMessenger` 发结果**（S3 清点不完整，MF-4）：夹复制结果 `:985-990`、删夹结果 `:1157`、夹批量更新汇总 `:1833-1835`（正是 P1 会改文案那条）；标签编辑提交失败 `local_favorites.dart:907`（`:904-919`，`ScaffoldMessenger.maybeOf(ctx)`，对话框经 `App.globalContext` 打开于 `:936-937`）；另有 `network_favorites_page.dart:471`、`favorite_group_actions.dart:522` | `main_favorites_page.dart:985-990`、`:1157`、`:1833-1835`；`local_favorites.dart:907`（`:904-919`、`:936-937`）；`network_favorites_page.dart:471`；`favorite_group_actions.dart:522` |

### 3.5 更新信息（S2 第三漏点）

| 事实 | 锚点 |
|---|---|
| `favoriteSourceKeyForType` 只认 `0/1/2/6`，其余 `default: return null`；注释「komiic 无详情能力」已过时 | `lib/foundation/local_favorites_update.dart:59-72`（注释 `:54-58`） |
| 调用点 `favoriteSourceKeyForType(comic.type.key)`，`loader==null → unsupported++` | `:136-141` |
| 全不支持汇总文案「这 N 条都不支持更新（仅支持 Picacg / 禁漫 / E-Hentai / NHentai）」 | `:208-219`（`:210-211`） |
| 更新对话框范围说明写死同四源 | `lib/components/local_favorite_update_dialog.dart:76-80` |
| Komiic 已实现 `loadComicInfo` | `lib/comic_source/built_in/komiic.dart:139-151`（`comicPageBuilder:155`、`idMatcher:167`） |
| 内置在线源 6 个：picacg/jm/ehentai/nhentai/pixiv/komiic；`requiresLogin` 默认 true | `lib/comic_source/comic_source.dart:124-125`、`:80` |
| 图片收藏已有 Komiic 在线详情分支与 id 归一（可复用口径） | `lib/pages/image_favorites_open.dart:351-363`、`_komiicRawId :267-289` |
| 既有单测显式锁定 Komiic 不可用 | `test/local_favorite_cover_open_test.dart:77-82` |

## 4. 执行范围（P0 / P1 / P2）

### 4.1 P0（必须完成，本轮核心；不修用户最痛）

**1. 统一 type 等价判定（第一步，先做）**

- 在 `lib/foundation/local_favorites.dart` 提供**公开** API（复用既有私有 `_equivalentFavoriteTypeKeys :75-93` 的口径，不另存名单）：
  - `Set<int> favoriteTypeEquivalentKeys(int type) => Set<int>.of(_equivalentFavoriteTypeKeys(type));`（返回副本）
  - `bool favoriteTypeEquals(FavoriteType a, FavoriteType b) => _equivalentFavoriteTypeKeys(a.key).contains(b.key) || _equivalentFavoriteTypeKeys(b.key).contains(a.key);`
  - `int favoriteTypeCanonicalKey(int type)`：把 `8`/`'Komiic'.hashCode` → `8`、`9`/`'pixiv'.hashCode` → `9`，其余原样返回（供 switch 前归一）。
- 页面层统一改用：`local_favorites.dart` 内**三处**直接判定全部改 `favoriteTypeEquals`——
  - `:184`（`_resolveLocalFavoriteBatchTarget` 的 `comic.type == FavoriteType.komiic`）；
  - `:236`（`_loadLocalFavoriteBatchDownloadPlan` 的 `comic.type == FavoriteType.komiic`）；
  - **`:219-221`（`FavoriteOpenLocal` 分支白名单 `comic.type != FavoriteType.picacg && comic.type != FavoriteType.jm && comic.type != FavoriteType.komiic`）**——漏改它会在 P1 补 `komiic<id>` 候选后让已下载 Komiic 落 `:222-223` 抛「已下载，已跳过」，与 picacg/jm 行为不一致。
  - `resolveOpenTarget` 的 supports 列表（`:481-485`）逐条替换（不写「等」）：`FavoriteType.jm`→`favoriteTypeEquals(comic.type, FavoriteType.jm)`、nhentai、picacg、ehentai、pixiv 各一条；**Pixiv legacy hash 纳入**（`favoriteTypeEquals` 自动覆盖 `'pixiv'.hashCode`）。
  - 说明：`buildOnlineComicPage` 新增行的 `if (spec.kind == FavoriteType.komiic)` 属**合法引用**（`spec.kind` 由 `resolveOnlineTargetSpec` 构造为 canonical `FavoriteType.komiic`，与 hash 无关），不匹配 `comic.type` 判定、不列入 §7.1-2 的 grep；该行保留，而 `_buildLocalFavoriteBatchPage`（`:193-198`）仍按下条**硬删除**。
  - 说明：`server_app_favorites.dart` 实为 `lib/server/server_app_favorites.dart`。
- **决策：不改读入归一 `fromRow`**。理由：`fromRow` 归一（把 hash 改成 8）会改变写回值/去重身份/导入导出/服务端 API（`server_app_favorites.dart` 直接读 int type）的既有契约；跨模块回归面覆盖收藏去重（`identity`/`comicExists` `local_favorites_comics.dart:77-88`、`_equivalentTypeList`）、复制/移动、导入导出、AI 工具、远程库，风险远高于「判定处等价」。判定处等价只影响页面读取口径，写库行为完全不变，且 `_equivalentFavoriteTypeKeys` 已被查询层验证可用。回归清单：执行后须验证 `comicExists`/`addComicWithoutNotification`/`deleteComic*`/`updateComicInfoWithoutNotification` 对 8 与 hash 仍等价（已有 `_equivalentTypeList` 路径不变）。

**2. S1：为 Komiic 补在线打开映射**

- `resolveOnlineTargetSpec` 增加 Komiic 分支：用 `favoriteTypeEquals(type, FavoriteType.komiic)` 判定（非 `type == FavoriteType.komiic`），归一 target（剥 `komiic`/`Komiic-` 前缀，复用 `image_favorites_open.dart:267-289` 的 `_komiicRawId` 规则或按 `komiic.dart:167` 的 `idMatcher` 校验），仅当结果为纯数字时返回 `OnlineTargetSpec(FavoriteType.komiic, id)`，否则 `null`。
- `buildOnlineComicPage` 增加 `if (spec.kind == FavoriteType.komiic) return KomiicComicPageV2(spec.id);`。
- `resolveOpenTarget` 的失败文案分支 `:481-488`：把 Komiic 纳入「在线标识不可用」的 supports 列表（`favoriteTypeEquals` 判定），使非法 Komiic target 提示「在线标识不可用」而非「来源暂不支持」。
- **硬步骤：删除 `_resolveLocalFavoriteBatchTarget`（`:183-191`）与 `_buildLocalFavoriteBatchPage`（`:193-198`）两处 Komiic 专用重复桥接**（因 §6.3-2a-1/2/3 已使公共 `resolveOnlineTargetSpec`/`buildOnlineComicPage` 支持 Komiic），并把 `_loadLocalFavoriteBatchDownloadPlan`（`:211-367`）改为只走公共解析器：
  - `:225` `final spec = _resolveLocalFavoriteBatchTarget(comic);` → `final spec = resolveOnlineTargetSpec(comic.target, comic.type);`
  - `:230` `final onlinePage = _buildLocalFavoriteBatchPage(spec);` → `final onlinePage = buildOnlineComicPage(spec);`
  - **删除 Komiic 专用分支 `:235-244`**（`:235-236` 条件 + `:237-244` 函数体），**保留 `:245-246` 通用 unavailable 分支** `else if (target is FavoriteOpenUnavailable) throw _LocalFavoriteBatchDownloadSkip(target.reason);`——它是所有其它源（hitomi/htManga/copyManga/default）的批量失败出口，删了会把文案从「其来源暂不支持在线打开」错变成 `:250` 的「无法识别此收藏来源」，违反 §7.3-6「其它源行为不变」。
  - `:239`、`:240` 是对被删函数的调用，随 `:235-244` 分支一并删除。
  - `:219-221` 白名单改 `favoriteTypeEquals(comic.type, FavoriteType.picacg) || favoriteTypeEquals(comic.type, FavoriteType.jm) || favoriteTypeEquals(comic.type, FavoriteType.komiic)`（保留 picacg/jm/komiic 三者，其余仍 skip）。
  - 只保留一套口径，杜绝「打开解析器一套、批量入口另一套」。

**3. S3：失败提示改走 Overlay 轻提示（脱离无 Scaffold 通道）**

- 见 §6.3-2b 的**统一改法**：(i) **两个宿主都登记 `feedbackContext`**——`ComicsPageView` State（`:1302` initState / `:1327` dispose）与 `_LocalFavoritesFolderState`（`:2081` initState / `:2088` dispose，该路由自带 Scaffold `:2314-2315`），`identical` 校验清理；`feedbackContext==null` 时 **`_notify` 直接 return（静默）**，**不再回退 `ScaffoldMessenger`**（回退＝原串页通道，见 §8.5）；(ii) `_updateSelectedComics`（`:1654-1657`）、标签编辑提交失败 `local_favorites.dart:907`（`:904-919`，改经 `feedbackContext` 发 Overlay，不可再用对话框 `ctx` 的 `ScaffoldMessenger`）与 `_RemoteFavoriteTile._open`（`:3019`/`:3026`/`:3037`）改走 Overlay；(iii) **跨库文件（`main_favorites_page.dart:985-990`/`:1157`/`:1833-1835`、`network_favorites_page.dart:471`、`favorite_group_actions.dart:522`）直接调公共 `showOperationFeedback(context, …)`**——不得调 `local_favorites.dart` 的文件级私有 `_showLocalFavoriteFeedback`（跨库不可编译）；(iv) 执行期 `rg "ScaffoldMessenger" lib/pages/favorites` 兜底核对，剩余命中仅允许「路由确有 Scaffold」者（如 `local_favorites.dart:2119` `_persistOrder`）。

**4. P0 验收（见 §7）**：`test/local_favorite_cover_open_test.dart:77-82` 更新；新增 `test/local_favorite_notify_page_test.dart`；`flutter analyze` 触碰文件 0 新增 issue。

### 4.2 P1（S2 三项映射）

1. `favoriteSourceKeyForType`（`local_favorites_update.dart:59-72`）补：`8` 及 `'Komiic'.hashCode` → `'komiic'`、`9` 及 `'pixiv'.hashCode` → `'pixiv'`；同步过时注释（`:54-58`）。
2. 同步汇总文案 `:208-219`（`:210-211`）与对话框 `local_favorite_update_dialog.dart:76-80`，把支持源扩为「Picacg / 禁漫 / E-Hentai / NHentai / Komiic / Pixiv」。
3. `candidateDownloadIds()` 链路 `_buildFavoriteDownloadIdCandidates`（`:147-200`）增加 Komiic 分支：先 `favoriteTypeCanonicalKey(type)` 归一，`case 8` 生成 `komiic<id>`（下载记录形态）与 `Komiic-<id>`（历史形态），并保留 `_addCustomFavoriteCandidates(candidates, target, 'Komiic')`；**并为 `case 9`（pixiv）补回 `_addCustomFavoriteCandidates(candidates, target, null)`**（hash 行归一后会从 default 改走 case 9，不补则丢 legacy 候选）。用 `Set` 幂等。
4. 「下载选中」依赖 1（type 判定已统一）+ 3（候选补齐）；未登录时把「来源已停用」文案校正为「请先登录该来源（或来源已停用）」（`local_favorites.dart:1404`）。
5. P1 验收：`test/local_favorite_cover_open_test.dart` 或新增用例断言 Komiic 数字 target 的候选含 `komiic<id>`；`favoriteSourceKeyForType(8/8hash)= 'komiic'`、`(9/9hash)='pixiv'`。

### 4.3 P2（文档与待办同步）

1. `docs/架构/` 对应模块页（本地收藏/收藏入口）补一节：Komiic 收藏 open resolver 登记、type 等价判定铁律「禁止页面层 `== FavoriteType.komiic`，用 `favoriteTypeEquals`」、提示统一走 `showOperationFeedback`（禁止在无 Scaffold 的收藏 tab 用 SnackBar）、`candidateDownloadIds` 含 `komiic<id>`。
2. 调研文档 `01-调研…md` 顶部加一行前提标注：「2026-12-02 后按 44 号计划修复；『未登记 Komiic』与『提示走根 messenger』成为历史前提（结论仍成立）」。
3. `交接待办.md`：把「无法打开的条目能否看到提示」相关未闭环项按实际情况更新或移出；新增「Komiic 收藏打开/多选/提示」本轮闭环情况（要做什么/为何/如何验证）。

## 5. 不执行的内容

1. **不改收藏库读入口径**：不动 `fromRow`/`fromJson` 的 `FavoriteType(row["type"])` 归一；不改 `_preferredStorageTypeKey`/`_preferredCustomFavoriteSourceKey` 的写入映射；不改去重/幂等/导入导出/服务端 API 契约。hash 治理只做「判定处等价」（§4.1-1）。
2. **不给主 tab 加常驻 Scaffold**；**不设** `MaterialApp.scaffoldMessengerKey`（对本题无效）；不改主 tab 布局/返回手势结构。
3. **不改** `operation_feedback.dart` 的动画/视觉/接口签名（只调用，不改内部）；不改其在 `navigation_bar.dart` 等既有用法。
4. **不做**新增页面/模块；不改网络层、数据库 schema、settings 槽位、下载管理器核心逻辑。
5. **不改** hitomi/htManga/copyManga 的「来源暂不支持在线打开」文案（它们确无在线源）；不改声明式 `custom_` 源既有打开路径（但提示通道随 `_notify` 统一改善）。
6. **不修**阅读器设置持久化（另有 41 号计划）、Pixiv 根搬迁、图片收藏/历史/远程库的其它功能。
7. **不做** release 构建、不卸载应用、不用 release 安装脚本（见 §执行约束与 AGENTS.md）。
8. **不做**与本主题无关的清理/格式化/重命名。

## 6. 具体执行步骤（到文件 / 函数 / 方法级）

> 执行顺序：先 §6.1 基线 → §6.2 类型判定（编译闸门）→ §6.3 S1 打开 + S3 提示（P0）→ §6.4 P1 映射 → §6.5 测试与静态 → §6.6 文档与收尾。每个阶段跑 `flutter analyze` 与对应测试；与计划前提冲突时停止并回写。

### 6.1 阶段 0：基线核对（只读，执行前必跑）

1. 记录基线：`git status --porcelain`、`git rev-parse --short HEAD`、`flutter analyze`（记 warning/info 数）。
2. 核对关键事实仍在（PowerShell `Select-String` 或 `rg`）：
   - `lib/pages/favorites/local_favorites.dart` → `resolveOnlineTargetSpec|buildOnlineComicPage|_notify|static void notify|_prepareLocalBatchComic|_buildFavoriteDownloadIdCandidates|_updateSelectedComics`；
   - `lib/foundation/local_favorites.dart` → `_equivalentFavoriteTypeKeys|_preferredStorageTypeKey|_buildFavoriteDownloadIdCandidates|candidateDownloadIds`；
   - `lib/foundation/local_favorites_update.dart` → `favoriteSourceKeyForType`；
   - `lib/components/operation_feedback.dart` → `showOperationFeedback`；`lib/components/navigation_bar.dart:218-221`。
   任一被改动，先在回写区记「预期 X 实际 Y」，据新事实调整本文对应步骤。
3. 跑一次基线测试并记录：`flutter test test/local_favorite_cover_open_test.dart`。

### 6.2 阶段 1：类型等价判定（`lib/foundation/local_favorites.dart`，P0 闸门）

1. 在 `lib/foundation/local_favorites.dart` **文件级、紧跟 `_canonicalFavoriteTypeIdentity`（`:95-104`）之后**新增三个公开函数（非私有；`FavoriteType` 类在 `:203-243`，故不放在类内）：
   ```dart
   /// 判断两个类型 key 是否等价（含 Komiic/Pixiv 的 hash 别名与 legacy key）。
   /// 口径与查询层 [_equivalentFavoriteTypeKeys] 一致，供页面层比较，禁止页面另存名单。
   bool favoriteTypeEquals(FavoriteType a, FavoriteType b) =>
       _equivalentFavoriteTypeKeys(a.key).contains(b.key) ||
       _equivalentFavoriteTypeKeys(b.key).contains(a.key);

   /// 公开的等价 key 集合（返回副本，调用方可安全修改），供需要多 key 判定的场景使用。
   Set<int> favoriteTypeEquivalentKeys(int type) =>
       Set<int>.of(_equivalentFavoriteTypeKeys(type));

   /// 归一到稳定的 canonical key：Komiic(8/hash)→8、Pixiv(9/hash)→9，其余原样。
   /// 供 switch 前归一；不改写任何落库值。
   int favoriteTypeCanonicalKey(int type) {
     if (type == 8 || type == 'Komiic'.hashCode) return 8;
     if (type == FavoriteType.pixiv.key || type == 'pixiv'.hashCode) {
       return FavoriteType.pixiv.key;
     }
     return type;
   }
   ```
   要求：注释写明「页面层必须用 `favoriteTypeEquals` 而非 `comic.type == FavoriteType.komiic` 的原因＝持久化 hash 与 key=8 不等价」。
2. 单测（新增 `test/local_favorite_type_equiv_test.dart` 或并入既有测试）：断言 `favoriteTypeEquals(FavoriteType('Komiic'.hashCode), FavoriteType.komiic) == true`（`FavoriteType('Komiic'.hashCode)` 是**非 const** 表达式）、`favoriteTypeEquals(FavoriteType(8), FavoriteType.komiic) == true`、`(0 vs 8) == false`、`favoriteTypeCanonicalKey('Komiic'.hashCode) == 8`、`favoriteTypeCanonicalKey('pixiv'.hashCode) == 9`。
3. `flutter analyze` 0 error 后进入下一步。

### 6.3 阶段 2：P0——S1 打开 + S3 提示

**2a. S1 打开映射（`lib/pages/favorites/local_favorites.dart`）**

1. `resolveOnlineTargetSpec`（`:109-155`）在 Pixiv 分支后、末尾 `return null` 前新增：
   ```dart
   if (favoriteTypeEquals(type, FavoriteType.komiic)) {
     final raw = target.trim();
     var id = raw;
     final lower = raw.toLowerCase();
     if (lower.startsWith('komiic')) {
       id = raw.substring(6).replaceFirst(RegExp(r'^[-_]+'), '').trim();
     } else if (raw.startsWith('Komiic-')) {
       id = raw.substring('Komiic-'.length).trim();
     }
     return RegExp(r'^\d+$').hasMatch(id)
         ? OnlineTargetSpec(FavoriteType.komiic, id)
         : null;
   }
   ```
2. `buildOnlineComicPage`（`:158-165`）在 pixiv 行后新增 `if (spec.kind == FavoriteType.komiic) return KomiicComicPageV2(spec.id);`；确认 `KomiicComicPageV2` 已 import（`lib/pages/online_comic/komiic_comic_page_v2.dart`）。
3. `resolveOpenTarget` 的失败文案（`:481-488`）把 `favoriteTypeEquals(comic.type, FavoriteType.komiic)` 纳入「在线标识不可用」条件。
4. **硬步骤：删除 `_resolveLocalFavoriteBatchTarget`（`:183-191`）与 `_buildLocalFavoriteBatchPage`（`:193-198`）**（因 2/3 已使公共解析器支持 Komiic），`_loadLocalFavoriteBatchDownloadPlan`（`:211-367`）改法：
   - `:225` → `final spec = resolveOnlineTargetSpec(comic.target, comic.type);`
   - `:230` → `final onlinePage = buildOnlineComicPage(spec);`
   - `:239`、`:240` 为对被删函数的调用，随 **Komiic 专用分支 `:235-244`** 一并删除；**`:245-246` 的通用 `else if (target is FavoriteOpenUnavailable) throw _LocalFavoriteBatchDownloadSkip(target.reason)` 必须保留**（其它源的批量失败出口，删了会把文案错变成 `:250` 的「无法识别此收藏来源」）。Komiic 正常情形现走 `:247` `FavoriteOpenOnline` 分支。
   - `:219-221` 白名单改 `favoriteTypeEquals(comic.type, FavoriteType.picacg) || favoriteTypeEquals(comic.type, FavoriteType.jm) || favoriteTypeEquals(comic.type, FavoriteType.komiic)`。
   只保留一套口径，杜绝「打开解析器一套、批量入口另一套」。

**2b. S3 提示（`lib/pages/favorites/local_favorites.dart` + `lib/pages/favorites/main_favorites_page.dart`）**

统一入口：新增文件级 helper（供 `_notify` 与逐处调用复用；**带 status 形参**，避免把中性/信息提示染成失败态）：
```dart
/// 收藏 tab 无 Scaffold，SnackBar 会被丢弃；统一走 Overlay 轻提示。
/// context 必须位于某个 Overlay entry 的子树内（收藏页路由即满足）。
void _showLocalFavoriteFeedback(BuildContext context, String message,
    {OperationFeedbackStatus status = OperationFeedbackStatus.success}) {
  if (!context.mounted) return;
  showOperationFeedback(context, message,
      kind: OperationFeedbackKind.localFavorite, status: status);
}
```
1. `OpenFavoriteComicHelper` 增加页面作用域上下文登记：`static BuildContext? feedbackContext;` 与 `static void bindFeedbackContext(BuildContext c) => feedbackContext = c;` / `static void clearFeedbackContext(BuildContext c) { if (identical(feedbackContext, c)) feedbackContext = null; }`。
2. `_notify`（`:497-512`，方法体 `:503-509`）改为**只用 `feedbackContext`，`null` 直接静默（不回退 SnackBar）**：
   ```dart
   static void _notify(String message,
       {OperationFeedbackStatus status = OperationFeedbackStatus.success}) {
     final ctx = feedbackContext;
     if (ctx == null || !ctx.mounted) return; // 无宿主（未绑定）→ 静默，绝不走根 messenger
     _showLocalFavoriteFeedback(ctx, message, status: status);
   }
   ```
   `notify`（`:512`）改为 `static void notify(String message, {OperationFeedbackStatus status = OperationFeedbackStatus.success}) => _notify(message, status: status);`。
   **为何删除 SnackBar 回退**：`ScaffoldMessenger.maybeOf(App.globalContext)` 是 MaterialApp 级根 messenger（`main.dart:596-598` 未设 `scaffoldMessengerKey`），语义与改造前完全相同——主 tab 无 Scaffold 时 debug 触发 SDK 断言（`scaffold.dart:318-322`）、release 入队，已下载 tab 保活的 `Scaffold`（`download_page.dart:751`）仍会领走队列，用户原报的串页仍可能复现（见 §8.5）。
   **状态语义映射**（should-fix 1，逐点写死）：默认 `success`（中性/信息）；`failed`——`open`/`read` 的 `FavoriteOpenUnavailable` 与 `catch`（`:557`/`:560`/`:587`/`:590`）、取消收藏失败 `:1042`、标签提交失败 `:907`、批量准备 catch `:1508`、复制/移动汇总失败 `:1732`/`:1772-1786`；`partial`——`_downloadSelectedComics` 汇总（`:1566`）有失败时；`success`——`:1444`/`:1478`/`:1485`（未选章/已跳过/已在队列，属信息）。禁止一律 `failed`。
   说明：`App.globalContext` 是 Navigator 自身 context，`Overlay.of` 取其祖先链取不到（会抛 "No Overlay widget found"，§3.4 SDK 事实），故任何 `showOperationFeedback` 都不得用它；本轮**不保留**任何根 messenger 回退。
3. **两个宿主都绑定 `feedbackContext`**：
   - `ComicsPageView` State（定义 `local_favorites.dart:1236`，**唯一构造点 `main_favorites_page.dart:2208`**）：`initState`（`:1302`）中 `OpenFavoriteComicHelper.bindFeedbackContext(context);`，`dispose`（`:1327`）中 `clearFeedbackContext(context)`。
   - `_LocalFavoritesFolderState`（本地搜索收藏夹路由，自带 Scaffold `:2314-2315`）：`initState`（`:2081`）绑定、`dispose`（`:2088`）清理。
   - 两处均由 `clearFeedbackContext` 内部的 `identical` 校验避免 A 路由清理时误清 B 路由。
4. `_updateSelectedComics`（`:1638-1664`）的 `ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(buildLocalFavoriteUpdateSummary(report).tl)))`（`:1654-1657`）改为：
   ```dart
   _showLocalFavoriteFeedback(
     context,
     buildLocalFavoriteUpdateSummary(report).tl,
     status: report.failed > 0
         ? OperationFeedbackStatus.failed
         : OperationFeedbackStatus.success,
   );
   ```
5. `main_favorites_page.dart` 的 `_RemoteFavoriteTile._open`：**三处** `ScaffoldMessenger.of(context).showSnackBar(...)`（`:3019`、`:3026`、`:3037`）改 `showOperationFeedback(context, <同文案>, kind: OperationFeedbackKind.localFavorite, status: OperationFeedbackStatus.failed)`；订正 `:3034-3035` 错误注释（tile 在收藏 tab **没有** Scaffold 祖先）。
6. **`LocalFavoritesFolder`（有 Scaffold）不退化（MF-1）**：该路由（`:2301-2312` build → `:2314-2315` Scaffold → 自建 `GridView` `:2378-2408` → `LocalFavoriteTile` `:2423`）**不含 `ComicsPageView`**，已按第 3 步在 `_LocalFavoritesFolderState`（`:2081`/`:2088`）绑定 `feedbackContext`；其 `notify`（`:1042`、`:2277`、`:2660`、`:2710`）改用 Overlay（该路由 Scaffold 之下、可见）→ 提示照常显示，**不经根 messenger、不会串页**。验收见 §7.2-3b。
7. **纳入 P0：收藏 tab 内其余 `ScaffoldMessenger` 站点逐处改公共 `showOperationFeedback`（MF-4，方案 (A)）**，context 用各 State 自身（均在路由内）；**下面前两个文件不是 `local_favorites.dart` 的 part，只能用公共 `showOperationFeedback`，不得调文件级私有 `_showLocalFavoriteFeedback`（跨库不可编译）**：
   - `main_favorites_page.dart:985-990` 夹复制结果（`showCopyMessage` 内 `messenger..clearSnackBars()..showSnackBar`）→ 改 `showOperationFeedback(context, message, kind: OperationFeedbackKind.localFavorite, status: <按语义>)`（不再依赖 messenger 变量）；
   - `:1157` 删除收藏夹结果（`final messenger = ScaffoldMessenger.maybeOf(context)` 及其后续 `messenger?.showSnackBar`）→ 改 `if (!mounted) return; showOperationFeedback(context, <同文案>, ...)`；
   - `:1833-1835` 夹批量更新汇总 `buildLocalFolderBatchUpdateSummary(...)` → `showOperationFeedback(context, message.tl, ...)`；
   - `network_favorites_page.dart:471`、`favorite_group_actions.dart:522` 同样改 `showOperationFeedback(context, ...)`。
   - `local_favorites.dart:907` 标签编辑提交失败（在 `LocalFavoriteTile` 内、同库）：`Navigator.pop(ctx)` 后对话框 route 的 Overlay host 已随 route 销毁，**不可**再对 `ctx` 取 `ScaffoldMessenger` 或 Overlay；改用 `OpenFavoriteComicHelper.notify('标签保存失败：$e', status: OperationFeedbackStatus.failed)`（经第 3 步绑定的 `feedbackContext` 发 Overlay）。
   - 兜底核对：执行期 `rg -n "ScaffoldMessenger" lib/pages/favorites` 后，凡落在无 Scaffold 收藏 tab 子树的站点必须清零；剩余仅允许「路由确有 Scaffold」者（如 `local_favorites.dart:2119` `_persistOrder`，`LocalFavoritesFolder` 自带 Scaffold），逐条在回写区说明。

### 6.4 阶段 3：P1——S2 三项映射

1. `favoriteSourceKeyForType`（`local_favorites_update.dart:59-72`）补：
   ```dart
   case 8: return 'komiic';
   case 9: return 'pixiv';
   default:
     if (typeKey == 'Komiic'.hashCode) return 'komiic';
     if (typeKey == 'pixiv'.hashCode) return 'pixiv';
     return null;
   ```
   并更新 `:54-58` 过时注释（Komiic/Pixiv 已实现 `loadComicInfo`）。
2. 汇总文案 `:210-211` 与对话框 `local_favorite_update_dialog.dart:76-80` 扩为「Picacg / 禁漫 / E-Hentai / NHentai / Komiic / Pixiv」。
3. `_buildFavoriteDownloadIdCandidates`（`local_favorites.dart:147-200`）：在 `switch` 前 `final canonical = favoriteTypeCanonicalKey(type); switch (canonical) { … }`；新增 `case 8:` 生成：
   ```dart
   case 8:
     final raw = target.trim();
     final id = raw.startsWith('Komiic-') ? raw.substring('Komiic-'.length) : raw;
     if (id.isNotEmpty) {
       _addCandidate(candidates, 'komiic$id'); // 下载记录 id（小写无连字符）
       _addCandidate(candidates, 'Komiic-$id'); // 历史形态
     }
     _addCustomFavoriteCandidates(candidates, target, 'Komiic');
     break;
   ```
   `case 9:`（pixiv）**必须保留 `_addCustomFavoriteCandidates(candidates, target, null);`**——因为 canonical 归一后，pixiv 的 hash 行会从原来的 `default` 分支**改走 case 9**；若不补这句，这两类行原本由 default 生成的 legacy 候选（`_legacyCustomFavoriteSourceKeys` 前缀）会丢失，属反向回归。
   用 `Set` 幂等。**准确表述**：不改动 1/2/3/4/6 分支产出；0（picacg）与 7（copyManga）及 default/声明式源维持既有分支；但 **pixiv hash 行归一后从 default 改走 case 9**，须由 case 9 显式补回 legacy 候选（见上）。
4. 未登录文案校正：`_prepareLocalBatchComic` 的 `:1400-1405` 把 `'来源已停用，无法下载'` 改为区分「来源未启用」与「未登录」两种文案（`source.requiresLogin && !source.isLoggedIn` → '请先登录该来源后再下载'）。
5. `flutter analyze` 0 error。

### 6.5 阶段 4：测试、静态与真机

1. 更新既有契约（两处）：
   - `test/local_favorite_cover_open_test.dart:77-82`：把 `FavoriteType(8)` 一条改为断言 `resolveOnlineTargetSpec('123', const FavoriteType(8))` 返回非 null 且 `kind.key == 8`；`:86` 用例名「四个内置源各自构造正确页面」改「**五个内置源**各自构造正确页面」；`:77` 用例标题「无网络层的源一律不可用（U06）」删去对 8 的覆盖（改为对 3/4/7 仍断言 null）。
   - **`test/local_favorite_update_info_test.dart:234-248`（MF-3，P1 映射补全后会直接变红，必须同步）**：用例「只有四源被认为支持更新」改为断言：`favoriteSourceKeyForType(8)=='komiic'`、`favoriteSourceKeyForType('Komiic'.hashCode)=='komiic'`、`favoriteSourceKeyForType(9)=='pixiv'`、`favoriteSourceKeyForType('pixiv'.hashCode)=='pixiv'`，且 `supportsFavoriteInfoUpdate` 对上述为 true；`hitomi/htManga/copyManga`（与未知 key）仍 `null`/`false`。用例名相应改「支持更新的来源含 Komiic/Pixiv」。
2. 新增 `test/local_favorite_notify_page_test.dart`：pump 收藏页（含一个 Komiic 条目）→ 触发一个 notify（或直接调 `OpenFavoriteComicHelper.notify('测试提示')`）→ 断言当前页 Overlay 出现该文本（找 `OperationFeedbackKind.localFavorite` 的胶囊/文本），且根 messenger 未入队（不出现于已下载页）。**夹具参考现有**：`test/favorite_export_entries_test.dart:235`（pump `ComicsPageView`）、`test/local_favorites_selection_frame_test.dart:265`、以及 `test/operation_feedback_test.dart:94`（`showOperationFeedback(kind: OperationFeedbackKind.localFavorite)` 断言范式）；**不要引用不存在的 `test/batch_download_feedback_*`**。另补一条：pump `LocalFavoritesFolder` 路由（自带 Scaffold，`_LocalFavoritesFolderState` 已绑定 `feedbackContext`）→ `notify('测试提示')` → 断言提示在该路由 Overlay 可见、不经根 messenger（MF-1 验收）。
3. 按 §7 全量跑定向测试：`flutter analyze`、`flutter test test/local_favorite_cover_open_test.dart test/local_favorite_notify_page_test.dart test/local_favorite_type_equiv_test.dart`，以及收藏库相关 `test/local_favorite_*`、`test/local_favorites_*`、`test/batch_download_session*`。
4. 真机（debug/profile，保留数据，明确设备 ID）按 §7.3 走；未做则状态 `部分完成`。

### 6.6 阶段 5：文档与收尾

1. §4.3 的架构页补节、调研文档前提标注、`交接待办.md` 更新。
2. `git diff --check`；`git status --short` 只出现预期文件；按 §7 逐条自查；在 `## 执行结果回写` 追加事实层/经验层；真机未完成则置 `部分完成` 并在待办登记（要做什么/为何未完成/如何验证）。

## 7. 验收标准（可观察、可测试、可复跑）

### 7.1 静态与结构

1. `flutter analyze` **0 error**；新增 warning/info 与执行前基线一致或更少（记录数量）。
2. grep 白名单：
   - `rg -n "comic\.type\s*[!=]=\s*FavoriteType\.komiic" lib/pages/favorites/local_favorites.dart` → **0 命中**（`comic.type` 三处 `:184`/`:219-221`/`:236` 已全部改 `favoriteTypeEquals` 或随被删分支消失）。**`buildOnlineComicPage` 新增行的 `spec.kind == FavoriteType.komiic` 属合法引用（比较的是 `spec.kind` 不是 `comic.type`），不匹配本 grep，无需处理**；`_buildLocalFavoriteBatchPage`（`:193-198`）按 §4.1-2 硬删除，不存在「保留」并存。
   - `rg -n "ScaffoldMessenger" lib/pages/favorites` → `_notify` 方法体**不再出现** `ScaffoldMessenger`（已删回退）；`_updateSelectedComics`、`local_favorites.dart:907`、`_RemoteFavoriteTile._open`（`:3019/:3026/:3037`）、`main_favorites_page.dart:985-990/:1157/:1833-1835`、`network_favorites_page.dart:471`、`favorite_group_actions.dart:522` 均已改 `showOperationFeedback`/`notify`；剩余命中仅允许「路由确有 Scaffold」者（`local_favorites.dart:2119` `_persistOrder`，`LocalFavoritesFolder` 自带 Scaffold），逐条在回写区说明。
   - `rg -n "App\.globalContext" lib/pages/favorites/local_favorites.dart` → `_notify` 内**不再取之**（已无回退）；其它非提示用途可保留，逐条核对。
3. `git diff` 预期范围：`lib/foundation/local_favorites.dart`、`lib/foundation/local_favorites_update.dart`、`lib/pages/favorites/local_favorites.dart`、`lib/pages/favorites/main_favorites_page.dart`、`lib/pages/favorites/network_favorites_page.dart`、`lib/pages/favorites/favorite_group_actions.dart`、`lib/components/local_favorite_update_dialog.dart`、`test/local_favorite_*`、文档；无其它模块改动。

### 7.2 单元 / Widget 测试（可复跑闸门）

1. `test/local_favorite_cover_open_test.dart`（更新后）：`resolveOnlineTargetSpec('123', FavoriteType(8))` 返回非 null 且 `kind.key==8`；`resolveOnlineTargetSpec('Komiic-123', …)` 得 id `'123'`；`resolveOnlineTargetSpec('abc', …)` 为 null；`buildOnlineComicPage(OnlineTargetSpec(FavoriteType.komiic,'1'))` 为 `KomiicComicPageV2`。
2. 新增 `test/local_favorite_type_equiv_test.dart`：`favoriteTypeEquals` 对 8/hash/9/hash 的等价与非等价断言（§6.2-2）；`favoriteTypeCanonicalKey` 归一断言。
3. 新增 `test/local_favorite_notify_page_test.dart`：pump 收藏页 → `OpenFavoriteComicHelper.notify('测试提示')` → 断言提示文本出现在**当前页** Overlay，且不出现在「已下载」页（§6.5-2）。
3b. 同一测试文件补两条 **MF-1 防退化/防串页**：
   - 主 tab（pump `ComicsPageView` 会绑定）→ `notify` → 提示出现在当前页 Overlay；
   - **主 tab 无绑定（不 pump 任何宿主）时直接调 `OpenFavoriteComicHelper.notify('x')` → 不抛断言、不向根 `ScaffoldMessenger` 入队**（用 fake/`ScaffoldMessenger` 记录器断言 `showSnackBar` 未被调用；验证 `feedbackContext==null` 走静默而非根 messenger）。
   - `LocalFavoritesFolder` 路由（自带 Scaffold，含 `_LocalFavoritesFolderState` 绑定）→ `notify` → 提示在**该路由** Overlay 可见、不串到已下载页。
4. `favoriteSourceKeyForType`（含 **MF-3** `test/local_favorite_update_info_test.dart:234-248` 更新后）：`8`/`'Komiic'.hashCode` → `'komiic'`、`9`/`'pixiv'.hashCode` → `'pixiv'`、`supportsFavoriteInfoUpdate` 对上述为 true；`0/1/2/6` 不变；`3/4/7` 及未知 key 仍 null/false。
5. `candidateDownloadIds()`：`FavoriteType(8)`/`FavoriteType('Komiic'.hashCode)` 且 target `'123'` → 候选含 `'komiic123'` 与 `'Komiic-123'` 与 `'123'`；**对 0/1/2/3/4/6/7/9 及 default/声明式源做快照比对**（含 pixiv `FavoriteType(9)` 与 `FavoriteType('pixiv'.hashCode)` 双快照，确认 hash 行进 case 9 后 legacy 候选不缺）。
6. 既有收藏库测试全绿（`comicExists`/`addComic`/`deleteComic`/`updateComicInfo` 对 8 与 hash 等价）。

### 7.3 真机（debug/profile，保留用户数据，明确设备 ID；**执行期验证，未做则状态为部分完成**）

1. **S1 主路径**：收藏 tab → 含 Komiic 条目的夹 → 点条目 → 进入 `KomiicComicPageV2`；设置 52 分别开/关各验一次（点按/阅读两条路）。
2. **S3 提示**：对一个真的不可用条目（如 hitomi 历史类型）点按 → 提示出现在收藏页本身，4 秒内切到已下载页也**不**在该页出现；在收藏 tab 做夹复制/删夹/夹批量更新，结果提示均出现在收藏页（MF-4 覆盖）。
3. **S2 下载选中**：登录 Komiic 且源启用 → 多选一个 Komiic → 「更多操作」→「下载选中」→ 进入章节选择器并能入队；未登录 → 出现「请先登录」而非「来源已停用」。
4. **S2 更新信息**：多选 Komiic →「更新信息」→ 弹进度框并能更新（网络/登录允许时）；不再出现「仅支持四源」。
5. **本地优先**：已下载的 Komiic 收藏（下载 id `komiic<id>`）点按 → 直接进本地详情（不报「没有本地下载」）。
6. **回归**：JM/NH/Picacg/EH/Pixiv 收藏的打开与提示不变；复制/移动/删除/导出清单正常。
7. **构建约束**：只允许 `flutter build apk --debug` / `--profile`（或对应桌面 debug/profile）；不跑 release；不 `adb uninstall`；安装前确认 APK 存在并指定设备 ID。

### 7.4 「部分完成」判定

- 静态 0 error + 全部自动化测试通过 + 至少 §7.3 的 S1/S3 真机项完成 → `已完成`。
- 若自动化通过但真机项未做（无设备/未登录）→ `部分完成`，在回写区与 `交接待办.md` 登记未验证项及验证方式（要做什么/为何未完成/如何验证）。
- 任一 P0 项未过自动化 → `部分完成`，另开修复计划，不改本文原文。

## 8. 风险与注意事项

1. **类型判定与写库口径分离**：本轮只在「判定处等价」，不动 `fromRow` 归一与写入映射。执行中若有人提议改 `fromRow` 把 hash 归一为 8，必须按 §4.1-1 理由停止并回报——它会触碰去重（`comicExists`/`_equivalentTypeList`）、复制/移动、导入导出、AI 工具、服务端 API（`server_app_favorites.dart` 直接读 int type），回归面远大于收益。
2. **hashCode 脆弱性（方向 d）**：Dart `String.hashCode` 对**同一构建、同一 SDK 稳定，跨重启不变**（43 审查 S3 已澄清「重启后变」不成立）；真风险在于**跨 SDK 版本、跨平台（VM vs dart2js/web）可能不同，以及哈希碰撞**。因此「把 hashCode 当持久键」本身脆弱，本轮通过判定处等价 + canonical 归一缓冲；长期是否迁移为稳定 int 需要另立计划（不在本轮）。
3. **Overlay 上下文必须取自路由内部**：`showOperationFeedback` 依赖 `Overlay.of(context)`（SDK 沿 `_RenderTheaterMarker` 祖先链查找）；`App.globalContext`（Navigator 自身 context）取不到根 Overlay 会抛 "No Overlay widget found"。因此收藏 tab 用 `ComicsPageView` / `_LocalFavoritesFolderState` 登记的 `feedbackContext` 或各 State 内 `context`；`App.globalContext` **既不用它调 `showOperationFeedback`，也不再用作任何提示回退**（回退＝原串页通道）。
4. **提示可视化差异**：Overlay 轻提示与 SnackBar 是两套视觉/交互；切换后收藏 tab 全部 `notify`（复制/移动/批量下载/删除/取消收藏等）统一改用 Overlay，需确认图标/文案/时长符合预期（`OperationFeedbackKind.localFavorite` 为本地收藏语义）。状态映射按 §6.3-2b：中性/信息提示用 `success`，真错误才 `failed`，部分成功 `partial`——不得一律 `failed`。
5. **`feedbackContext` 的生命周期与「无宿主静默」**：两个宿主（`ComicsPageView` `:1302`/`:1327`、`_LocalFavoritesFolderState` `:2081`/`:2088`）绑定/清理，`clearFeedbackContext` 用 `identical` 避免误清；页面都未绑定时 `_notify` **直接 return（静默）**，不得抛异常、**不得回退根 messenger**（回退会让 debug 断言/已下载 tab 领走队列，即原串页，见 §8.3）。若提示在切页瞬间丢失，属可接受降级（优于错误串页）。
6. **既有测试契约变更（两条）**：① `test/local_favorite_cover_open_test.dart:77-82` 明确断言 Komiic 不可用，必须同步改（`:86` 用例名改「五个内置源」）；② **`test/local_favorite_update_info_test.dart:234-248`** 用例「只有四源被认为支持更新」断言 Komiic 为 null/false，P1 补映射后必红，必须改为 komiic/hash→`'komiic'`、pixiv/hash→`'pixiv'`、hitomi/htManga/copyManga 仍 null。修改理由写入回写区（契约从「Komiic 无网络层不可用/不支持更新」变为「可在线打开/支持更新」）。
7. **批量入口去重（硬步骤，非分叉）**：两个 Komiic 专用桥接函数（`:183-191`/`:193-198`）**必须删除**（见 §4.1-2、§6.3-2a-4），`_loadLocalFavoriteBatchDownloadPlan`（`:211-367`）的 `:225`/`:230`/`:239`/`:240` 与 **`:235-244`（Komiic 专用分支）删除、`:245-246`（通用 unavailable 分支）保留**。删除后须确认整链仍能取到 `KomiicComicPageV2` 与章节列表、其它源跳过文案不变；两套口径**不得**并存。
8. **未登录文案**：`:1404` 的「来源已停用」实为未登录，校正后要区分两种门（`!isEnabled` vs `requiresLogin && !isLoggedIn`），避免误报。
9. **`candidateDownloadIds` 幂等与 hash 兼容**：新增 `komiic<id>` 候选用 `Set` 去重；不改动 1/2/3/4/6 分支产出，0/7/default 维持既有分支；**pixiv hash 行归一后会从 default 改走 case 9，须由 case 9 显式补 `_addCustomFavoriteCandidates(..., null)` 保留 legacy 候选**；须用「`FavoriteType(8)`/`FavoriteType('Komiic'.hashCode)`/`FavoriteType(9)`/`FavoriteType('pixiv'.hashCode)`」四形态快照验证，避免只在稳定 key 上验。
10. **本地搜索入口不退化（MF-1）**：`LocalFavoritesFolder` 自建 `Scaffold` + `GridView`，**不渲染 `ComicsPageView`**；已按 §6.3-2b-3 在 `_LocalFavoritesFolderState`（`:2081`/`:2088`）绑定 `feedbackContext`，其 notify 走 Overlay（在自身 Scaffold 之下、可见）、**不经根 messenger**。严禁把它做成「不绑定、依赖根 messenger 回退」，否则该路由提示会串页或丢失。
11. **构建与安装约束**：只做 debug/profile；不跑 release；不卸载、不删除用户数据；安装前确认 APK 路径与设备 ID（见 §执行约束与 `AGENTS.md`）。
12. **文档边界**：只追加架构页一节与调研顶部前提标注；不重写 01 调研全文，不改 43 审查原文。

## 9. 诊断思路与关键结论

用户：【本地收藏里 kom 源条目点不开；多选「更多操作」也随之不可用；点击的提示没在收藏页出现，跑到已下载页去了。】

读码结论：

1. **三症状同源，不是三个 bug**：S1（点不开）与 S3（提示串页）是同一失败路径的前后两段；S2（更多操作失效）在这条链上叠了「类型判定绕过」与「源映射未同步」两个漏点。详见 §3。
2. **S1 缺的是「登记」，不是「能力」**：`KomiicComicPageV2`、`comicPageBuilder`（`komiic.dart:155`）、`loadComicInfo`（`:139-151`）、`idMatcher`（`:167`）都在；收藏 target 是裸 id（`KomiicComicPageV2(comicId)` 构造入参即裸 id）。缺的是 `resolveOnlineTargetSpec`/`buildOnlineComicPage`（第十轮四源实现）没跟上第十八轮 Komiic 接入，只在一个后来新增的批量入口里局部绕过（`:183-198` 注释自证）。
3. **隐藏前置＝type 不被等价对待**：Komiic 收藏落库 type 是 `'Komiic'.hashCode`（写入 `local_favorites_comics.dart:14` → `local_favorites.dart:55-65`/`:106-109`，读回不归一 `:424-433`），而页面层 `comic.type == FavoriteType.komiic`（`:184`、`:236`）按 `key` 比较（`:238-239`）对 hash 恒 false。**所以方向 a 若不先统一类型判定，会「改了却仍然点不开」**——这是本调研最有价值的发现，本计划把它写成 P0 第一步（§4.1-1、§6.2）。
4. **S3 是「归属错误」不是「页面切走」**：收藏 tab 子树无 Scaffold（`main_page/build→NaviPane`、`MainPaneHost`、`MainFavoritesPage`、`ComicsPageView` 全链无 Scaffold）；`_notify` 走根 messenger（`App.globalContext`＝`navigatorKey.currentContext`）；根 messenger 只挂到已注册 Scaffold，后注册的 `DownloadPage`（`download_page.dart:751`）领走队列 → 串到已下载页。项目自己在 `navigation_bar.dart:218-221` 记录过同一结论并改用 OverlayEntry。
5. **方案对比结论**：
   - 提示：复用 `showOperationFeedback`（Overlay）**采用**；「给主 tab 加常驻 Scaffold」**否决**（改变主 tab 布局/返回手势基础结构，回归面最大）；「仅设 `scaffoldMessengerKey`」**否决**（问题是没有 Scaffold 承载，不是拿不到 messenger）。
   - 类型：判定处等价 + 公开 `favoriteTypeEquals`/`favoriteTypeCanonicalKey` **采用**；读入归一 `fromRow` **否决**（跨模块契约回归面大，见 §4.1-1）。
6. **关键假设**（执行中发现不成立则停止并回写）：
   - `_equivalentFavoriteTypeKeys :75-93` 的口径对 8/hash/9/hash 的等价成立（已实读）。
   - `showOperationFeedback` 在收藏页路由内部 context 上能成功插入 Overlay（`navigation_bar.dart` 同构用法可证）。
   - `KomiicComicPageV2` 构造入参为裸 id，`resolveOnlineTargetSpec` 归一出纯数字即可用（`komiic.dart:167` idMatcher `^(?:komiic)?\d+$`）。
   - 已下载 Komiic 下载 id 为 `komiic<id>`（`online_download_manager.dart:213-217`），补候选后能命中本地。

## 执行约束

执行 AI 必须遵守：

- 只执行本计划明确列出的范围；如遇到影响结果的不确定点、计划与项目冲突，或涉及破坏性/高风险操作，必须先向用户确认。
- 执行前先将顶部状态改为“执行中”，并更新“最后修改时间”。
- 执行前提炼本计划的核心目标与产品语义；涉及多模式、多角色、多数据源或多状态分支时，必须明确读取来源、操作目标、保存位置和失败处理。
- 执行时按用户可见的完整工作流验收，不能只改或只测单个接口、组件、按钮。
- 执行完成前按验收标准逐条自查；只完成部分能力时，不得标记为已完成。
- 不得删除、覆盖或重写本计划原文；执行结果只能按“执行者 + 时间”追加到文档末尾的“执行结果回写”区。
- 回写时必须同步更新顶部状态与“最后修改时间”：全部完成为“已完成”，仅部分完成或执行失败为“部分完成”，用户取消或明确不再执行为“已废弃”。
- 回写分事实层与经验层。事实层每次必填：验收/测试流程、实际完成内容、本轮执行边界（覆盖了什么 + 明确未覆盖什么及原因）、过程概述、是否遇到问题、未完成事项、相关文件/结果位置。
- 经验层按触发条件填，本轮真涉及即必填，未涉及标“本轮无”，不得整体省略：架构决策与理由（含被否决方案）、接口/行为契约、根因推理链（遇到问题时）、踩坑与“不要再走的路”、技术约束/铁律（标来源强度）、模块职责演变、残余风险/未验证假设。原因：本计划很可能在版本库之外、随会话易失，这些执行当下才掌握、事后从代码反推不出来的信息若不当场记下，后续更新长期文档时将永久丢失。
- 失败或部分完成后的修复应另开新计划，不修改本计划原文。

## 修订记录（按 45 审查 must-fix）

> 依据：`docs/计划/round-01/45-审查-计划审查-本地收藏komiic打开与提示归属修复.md`（结论「需修复」，4 条 must-fix + 若干 should-fix）与 `docs/计划/round-01/46-复审-计划审查-本地收藏komiic打开与提示归属修复.md`（结论「需修复」，3 条 must-fix）。本区只更新计划文本，不删原内容；最后修改时间随各轮修订同步。

### 第一轮（按 45 审查 must-fix，最后修改 2026-12-02 01:44）

**must-fix**

1. **MF-1（错误代码事实）**：原 §3.4 表格行 116 与 §6.3-6 称「收藏 tab 与 `LocalFavoritesFolder` 都渲染 `ComicsPageView`」不成立。实读：`LocalFavoritesFolder`（`local_favorites.dart:2301-2312`）自建 `Scaffold`（`:2314-2315`）+ `GridView`（`:2378-2408`）+ `LocalFavoriteTile`（`:2423`），**不含 `ComicsPageView`**；`ComicsPageView` 定义 `:1236`、唯一构造点 `main_favorites_page.dart:2208`。已改：§3.4 表格行改写为真实结构；§6.3-2b 第 2 步 `_notify` 采用「`feedbackContext==null` 时回退 `ScaffoldMessenger.maybeOf(App.globalContext)`」方案（MF-1 裁决二选一，取 ②）。（**注：该「回退 SnackBar」取舍已被第二轮 must-fix-1 废止并删除，见下。**）
2. **MF-2（type 清单漏项 + 验收不可满足）**：补第三处直接判定 `:219-221` 的 `comic.type != FavoriteType.komiic`（`FavoriteOpenLocal` 白名单）到 §4.1-1、§6.3-2a-4、§8.7；验收 grep 改为 `comic\.type\s*[!=]=\s*FavoriteType\.komiic`（§7.1-2）。
3. **MF-3（漏既有测试契约）**：点名 `test/local_favorite_update_info_test.dart:234-248`（用例「只有四源被认为支持更新」断言 Komiic 为 null/false）会因 P1 补映射变红；在 §6.5-1、§7.2-4、§8.6 给出改后断言（komiic/hash→`'komiic'`、pixiv/hash→`'pixiv'`；hitomi/htManga/copyManga 仍 null）。
4. **MF-4（S3 清点不完整）**：取方案 (A)，纳入 P0 逐处改用 `showOperationFeedback`——`main_favorites_page.dart:985-990`（夹复制结果）、`:1157`（删夹结果）、`:1833-1835`（夹批量更新汇总）、`network_favorites_page.dart:471`、`favorite_group_actions.dart:522`。

**should-fix（顺带吸收）**

- **SF-5**：`favoriteTypeEquivalentKeys` 注释「只读视图」改「返回副本」并实返回 `Set<int>.of(...)`；位置写「文件级、紧跟 `_canonicalFavoriteTypeIdentity`（`:95-104`）之后」；`FavoriteType('Komiic'.hashCode)` 删「由 const 构造」说法（非 const）。
- **SF-6**：`case 9` 保留 `_addCustomFavoriteCandidates(candidates, target, null)`（pixiv hash 行归一后从 default 改走 case 9，不补则丢 legacy 候选）；候选快照补 0/7/default 与 pixiv(9)/'pixiv'.hashCode 双形态；修正「不影响 9/default 现有行为」为准确表述（§4.2-3、§6.4-3、§8.9、§7.2-5）。
- **SF-7**：`test/local_favorite_cover_open_test.dart:86` 用例名「四个内置源」改「五个内置源」；§6.5-1「组标题」改「用例标题」（`:77`）。
- 另吸收：SF-1（status 语义映射）、SF-2（feedbackContext 生命周期/回退说明）、SF-3（测试夹具改引 `test/favorite_export_entries_test.dart:235`/`test/operation_feedback_test.dart:94`）、SF-4（错误注释行号校正为 `:3034-3035`）、SF-8（supports 列表逐条列出、Pixiv legacy hash 纳入）。

### 第二轮（按 46 复审 must-fix，最后修改 2026-12-02 01:59）

> 说明：本轮 **取代** 第一轮 MF-1 的「SnackBar 回退」取舍（该回退＝原串页通道，已删）；并修正删除范围、helper 可见性、漏站点与 diff 范围。

**must-fix-1（MF-1 回退仍走根 messenger，与 §8.5 矛盾）**：**删除** `feedbackContext==null` 时回退 `ScaffoldMessenger.maybeOf(App.globalContext)` 的方案（语义与改造前完全相同：主 tab 无 Scaffold 时 debug 触发 SDK 断言 `scaffold.dart:318-322`、release 入队，已下载 tab 保活的 `download_page.dart:751` 仍会领走队列 → 原串页仍可能复现）。改为**两宿主都绑定**：除 `ComicsPageView`（`:1302`/`:1327`）外，`_LocalFavoritesFolderState.initState/dispose`（`:2081`/`:2088`，该路由自带 Scaffold `:2314-2315`）同样 `bindFeedbackContext`/`clearFeedbackContext`（同一 `identical` 校验）；`feedbackContext==null` 回到「直接 return（静默）」。已同步改 §4.1-3、§6.3-2b-2/3/6/7、§8.3、§8.5、§8.10、§7.1-2、§7.2-3b，并新增「主 tab 无绑定时 notify 不抛断言、不产生根 messenger 排队（fake ScaffoldMessenger 记录）」测试。

**must-fix-2（删除范围误含通用分支 + 允许项矛盾）**：§4.1-2 与 §6.3-2a-4 的「`:235-246` 整段删除」改为「**删除 Komiic 专用分支 `:235-244`，保留 `:245-246` 通用 unavailable 分支**」（`:245-246` 是 `else if (target is FavoriteOpenUnavailable) throw skip(target.reason)`，删了会让 hitomi/htManga/copyManga/default 的批量失败文案从「其来源暂不支持在线打开」错变为「无法识别此收藏来源」，违反 §7.3-6）。删掉 §4.1-1 与 §7.1-2 把 `:194 spec.kind == FavoriteType.komiic` 列为「允许项」的表述，改写为「`buildOnlineComicPage` 新增行的 `spec.kind ==` 属合法引用、不匹配本 grep」；§8.7 保持硬删除。

**must-fix-3（MF-4 调用面不可编译、漏站点、diff 范围未同步）**：① 跨库文件（`main_favorites_page.dart:985-990`/`:1157`/`:1833-1835`、`network_favorites_page.dart:471`、`favorite_group_actions.dart:522`）**直接调公共 `showOperationFeedback`**，不得调 `local_favorites.dart` 的文件级私有 `_showLocalFavoriteFeedback`（跨库不可编译，`main_favorites_page.dart:39` 是 import 非 part）；② 补 `local_favorites.dart:907`（标签编辑提交失败 `:904-919`，对话框经 `App.globalContext` 打开 `:936-937`）进 P0：`Navigator.pop(ctx)` 后对话框 route 的 Overlay 已销毁，改用 `OpenFavoriteComicHelper.notify(..., status: failed)` 经 `feedbackContext` 发 Overlay；③ §7.1-3 的 `git diff` 预期范围补 `network_favorites_page.dart`、`favorite_group_actions.dart`。

**should-fix-1**：把「修订记录」移到 `## 执行结果回写` **之前**，保持回写区在文末（本轮已完成）。

**终审 47**：修正 §6.3-2a-4（`:264`）删除范围残留——「连同 `:235-246` 整段删除」改为「随 Komiic 专用分支 `:235-244` 删除，保留 `:245-246` 通用 unavailable 分支」，与同文档 §4.1-2（`:160`）、§8.7（`:411`）表述一致。

## 执行结果回写

执行 AI 在完成本计划后，必须在此处写回执行结果，且不得删除或覆盖原计划内容。
若计划被多次执行或多轮反馈，每条结果需带“执行者 + 时间”分隔，依次追加，不覆盖既有记录。

### 执行者：`<标识>` · 时间：`<YYYY-MM-DD HH:MM>`

**事实层（每次必填）**

- 验收/测试流程：<本次如何验证该计划已达成，给出可观察、可复跑的步骤与结果>
- 实际完成了什么：<>
- 本轮执行边界：本轮覆盖：<…>；本轮明确未覆盖：<…及原因>（不允许留空；无边界限制则写“全量覆盖，无刻意排除”）
- 大概执行过程：<>
- 是否遇到问题：<有/无 + 简述>
- 是否有未完成事项：<有则列出，含暂缓原因；无则写“无”>
- 相关文件或结果位置：<>

**经验层（触发即必填，未触发标“本轮无”）**

- 架构决策与理由：<涉及新增基类/模块拆分/引入新机制/否决某方案时填。每条「选择 X 而非 Y，原因是 Z」，被否决方案与否决理由一并记录> / 本轮无
- 接口/行为契约：<涉及跨组件协议（前缀分流、路由优先级、消息结构等）时填。「契约描述 | 约束方向（谁必须遵守）| 破坏后的静默失效表现」> / 本轮无
- 根因推理链：<上面“是否遇到问题”为“有”时填。「症状 → 排除假说A的依据 → 排除假说B的依据 → 决定性证据 → 锁定根因」，日志特征引用原文或关键词> / 本轮无
- 踩坑与“不要再走的路”：<有试过但失败/放弃的路径，或发现隐性约束（库的平台限制、API 非直觉行为、平台差异）时填。每条「❌ 路径X不可行，原因Y，触发条件Z」> / 本轮无
- 技术约束/铁律：<本轮归纳出“必须做/禁止做”的强制结论时填。每条标注【来源：踩坑归纳 / 推测待验】> / 本轮无
- 模块职责演变：<有文件新增/拆分/合并或函数语义变化时填。表格「文件 | 原职责 | 本轮后职责 | 迁入迁出方向」，新增填“无→当前职责”，删除填“原职责→已删除”> / 本轮无
- 残余风险/未验证假设：<有“改了但未真机验证”或“依赖某服务端/平台行为的假设”时填。每条「前提P → 若不成立的后果 → 验证方式（命令或步骤）」> / 本轮无
- 跨轮诊断模式（可选）：<本轮验证或强化了某条通用归因规则（如“热重启能恢复→坏的是单例而非Widget”）时填> / 本轮无

<后续若有反馈修改，继续在本区按“执行者 + 时间”追加，不新开文件（除非属于新意图或修复计划）。>

### 执行者：exec-44b（P0）+ exec-44c（S2/S3）+ exec-44-tail（收尾）+ 主代理 lead · 时间：2026-12-02 06:00

**事实层（每次必填）**

- 验收/测试流程（均为本次实际复跑，可复跑命令即文件名）：
  - `flutter test test/local_favorite_batch_test.dart` → **12 通过 / 1 失败**（共 13 条；唯一红为项目既有已知未解 `SQLite case conflict reports failed relations while valid folder succeeds`，见 `交接待办.md:331` 与 `docs/计划/round-01/06-计划-统一缓存体验优化与收藏分组.md:653`：`_pendingOps` 残留被 busy 门拒绝导致弹窗停留；用户已裁决保留，与 44 号改动无关）。
  - `flutter test test/favorite_query_display_workflow_test.dart` → **12/12 通过**。
  - `flutter test test/favorite_query_metadata_test.dart` → **6/6 通过**。
  - `flutter test test/image_favorite_open_target_test.dart` → **20/20 通过**。
  - `flutter test test/local_favorite_cover_open_test.dart` → **22/22 通过**。
  - `flutter test test/local_search_bidirectional_test.dart` → **10/10 通过**（32 号链路未受 44 号影响）。
  - 补充（44 号配套）：`test/local_favorite_notify_page_test.dart` → **4/4 通过**；`test/local_favorite_update_info_test.dart` → **19/19 通过**。
  - `flutter analyze lib/pages/favorites/local_favorites.dart lib/foundation/local_favorites.dart lib/foundation/local_favorites_update.dart lib/components/local_favorite_update_dialog.dart lib/components/operation_feedback.dart` → **No issues found**；另对 `lib/pages/favorites/favorite_group_actions.dart`、`main_favorites_page.dart`、`network_favorites_page.dart` 补跑 → 同样 **No issues found**。`git diff --check` → 通过（无输出）。
- 实际完成了什么：
  - **S1（点按/阅读打开）**：`lib/foundation/local_favorites.dart` 新增公开 `isSameFavoriteSource(FavoriteType a, FavoriteType b)`（复用 `_equivalentFavoriteTypeKeys` 口径，使运行期 `8` 与落库 `'Komiic'.hashCode` 等价）；`lib/pages/favorites/local_favorites.dart` 的 `resolveOnlineTargetSpec` 增加 Komiic 分支（裸数字与 `Komiic-` 前缀归一），`buildOnlineComicPage` 增加 `KomiicComicPageV2(spec.id)`；页面层直接 `comic.type == FavoriteType.komiic` 已全部替换为等价判定（`rg "comic\\.type\\s*[!=]=\\s*FavoriteType\\.komiic" lib/pages/favorites/local_favorites.dart` → 0 命中），覆盖打开、点击即读、`FavoriteOpenLocal` 白名单与批量下载目标解析。
  - **S2（多选更多操作）**：`favoriteSourceKeyForType` 补 `case 8 → 'komiic'`、`case 9 → 'pixiv'`，并在 `default` 兜底 `'Komiic'.hashCode` / `'pixiv'.hashCode`；`candidateDownloadIds()` 经 `_buildFavoriteDownloadIdCandidates` 新增 Komiic 分支，产出 `komiic<id>`（下载记录形态）、`Komiic-<id>`（历史形态）与既有自定义键前缀候选，`FavoriteType(8)` 与落库 hash 双形态均命中；`local_favorite_update_dialog.dart` 的「更新信息」说明文案扩为 Picacg / 禁漫 / E-Hentai / NHentai / Komiic / Pixiv。
  - **S3（提示归属）**：`OpenFavoriteComicHelper._notify` 改为只经 `feedbackContext` 的 `showOperationFeedback`（Overlay 轻提示），无宿主时直接静默、绝不回退根 `ScaffoldMessenger`；`ComicsPageView` 与 `_LocalFavoritesFolderState` 在 `initState`/`dispose` 绑定/清理 `feedbackContext`（`identical` 校验）；收藏 tab 内清点到的 `ScaffoldMessenger` 站点（`main_favorites_page.dart`、`network_favorites_page.dart`、`favorite_group_actions.dart`、`local_favorites.dart` 的更新汇总/复制/移动/标签提交等）统一改 `showOperationFeedback`；仅 `local_favorites.dart:2189` 的 `_persistOrder` 保留（该路由自带 Scaffold，属 §7.1-2 允许项）。
  - **改了哪些文件（`git diff --stat` 实际数字，工作区含其它会话改动，以下为 44 号相关文件）**：`lib/components/local_favorite_update_dialog.dart` `+2/-2`；`lib/foundation/local_favorites.dart` `+25/-0`；`lib/foundation/local_favorites_update.dart` `+15/-4`；`lib/pages/favorites/favorite_group_actions.dart` `+9/-6`；`lib/pages/favorites/local_favorites.dart` `+110/-34`；`lib/pages/favorites/main_favorites_page.dart` `+37/-34`；`lib/pages/favorites/network_favorites_page.dart` `+46/-10`；`test/local_favorite_cover_open_test.dart` `+101/-2`；`test/local_favorite_update_info_test.dart` `+10/-2`；合计 9 个已跟踪文件 **`+355/-94`**。另新增未跟踪文件 `test/local_favorite_notify_page_test.dart`（207 行）。
- 冲突处理：`main_favorites_page.dart` / `network_favorites_page.dart` 只做增量，未触碰 R18 的 hunk；已核对保留：`main_favorites_page.dart` 的 `_selectedNetworkSource`（`:224`）、`_hasAnyItems`（`:1361`）、`listedSources`（`:1945`）、`availabilityChanges`（`:323`/`:335`）；`network_favorites_page.dart` 的 `_favoriteSources`（`:1822`）、`availabilityChanges`（`:574`/`:651`）、`_source`（`:1816`）。
- 本轮执行边界：本轮覆盖：S1 打开链（等价判定 + 在线打开映射 + 页面层全部 `comic.type == FavoriteType.komiic` 站点）；S2 的源映射（Komiic/Pixiv 更新信息）与 Komiic 候选下载 id；S3 收藏 tab `_notify` 与清点到的 `ScaffoldMessenger` 站点；配套测试契约更新与新增 notify 测试。本轮明确未覆盖：§7.3 真机 S1/S2/S3 全项（无设备/未登录）；未改 `fromRow` 读入归一（按 §4.1-1 决策）；未改其它源行为；未单独新建 `test/local_favorite_type_equiv_test.dart`（等价判定用例已并入 `local_favorite_cover_open_test.dart`）。
- 大概执行过程：exec-44b 完成 P0（S1 + S3 + 公开等价判定）；exec-44c 完成 S2/S3 的映射与提示站点；主代理初步验证 `local_favorite_cover_open_test` 与 analyze；exec-44-tail 复跑六项定向回归、补跑 notify/update_info、核对 R18 hunk 与 grep 验收后完成本节回写。
- 是否遇到问题：有。`test/local_favorite_batch_test.dart` 1 条失败，定位为项目既有已知未解 `SQLite case conflict`（`交接待办.md:331` 已记录「用户已裁决保留」），44 号改动未触及批量对话框链路（`lib/pages/online_comic/local_favorite_actions.dart` 无改动，`local_favorites.dart` 基础库仅新增函数），非本轮引入。另发现计划 §6.4-4 的「未登录文案区分」未落地：`local_favorites.dart:1454` 仍把「来源未启用」与「未登录」统一报为「来源已停用，无法下载」，不影响本轮自动化验收，但真机 S2 未登录分支可能误报。
- 是否有未完成事项：有：§7.3 真机验收全部未做（无设备/登录态），含 S1 点按与点击即读（设置 52 开/关）、S3 提示不串页、S2「下载选中」与「更新信息」、本地优先、跨源回归；§6.4-4 未登录文案区分未实现；计划 §7.2-2 独立 `local_favorite_type_equiv_test.dart` 未单列（覆盖已并入既有测试）。真机验证方式见本计划 §7.3。
- 相关文件或结果位置：`docs/计划/round-01/44-计划-本地收藏komiic打开与提示归属修复.md`（本节）；`test/local_favorite_cover_open_test.dart`、`test/local_favorite_update_info_test.dart`、`test/local_favorite_notify_page_test.dart`；`交接待办.md:331`（已知红依据）。

**经验层（触发即必填，未触发标“本轮无”）**

- 架构决策与理由：
  1. **选择公开 `isSameFavoriteSource` 做「判定处等价」，而非改 `fromRow` 归一**：`fromRow` 是所有读取链的入口，改动会同时触碰去重（`comicExists`/`_equivalentTypeList`）、复制/移动、导入导出、AI 工具与服务端 API 的 int type 契约，回归面远大于收益；把等价收敛在一个公开判定里，既能让页面层摆脱 hash 差异，又不改变持久化与跨模块协议。被否决方案：`fromRow` 读入归一（理由同上）。
  2. **选择 Overlay 轻提示 `showOperationFeedback`，而非给主 tab 加常驻 Scaffold**：收藏 tab 子树（`NaviPane → MainPaneHost → MainFavoritesPage → ComicsPageView`）本来没有 Scaffold，加常驻 Scaffold 会改变主 tab 布局与返回手势的基础结构，回归面最大；仅设 `scaffoldMessengerKey` 也无效（问题是队列没有 Scaffold 承载者，不是拿不到 messenger）。沿用项目 `navigation_bar.dart` 已用 OverlayEntry 的既有结论。
- 接口/行为契约：
  - `isSameFavoriteSource(FavoriteType, FavoriteType) | 页面层任何来源等价判断必须调用；禁止再写 `comic.type == FavoriteType.komiic` | 破坏后对 `'Komiic'.hashCode` 落库条目静默失效：点按不跳页、批量下载被跳过、提示不可见。`
  - `candidateDownloadIds() | Komiic 必须产出 `komiic<id>`（下载记录 id 形态），并保留 `Komiic-<id>` 与 legacy 自定义键前缀候选 | 破坏后已下载的 Komiic 收藏被误判「没有本地下载」，本地优先失效。`
  - `OpenFavoriteComicHelper.feedbackContext | 收藏页宿主必须在路由内部 context 上 bind/clear；`null` 时 notify 静默，禁止回退根 messenger | 破坏后 SnackBar 再次被根 messenger 丢弃或被已下载页 Scaffold 领走，即用户原报的串页。`
- 根因推理链（对应「是否遇到问题」的批量测试红）：症状 `test/local_favorite_batch_test.dart` 的 `SQLite case conflict` 在 `until(result != null)` 超时；先排除 44 号改动——44 号对 `lib/foundation/local_favorites.dart` 只新增函数、对 `lib/pages/favorites/local_favorites.dart` 只改打开映射/提示，未改 `lib/pages/online_comic/local_favorite_actions.dart` 与 `local_favorite_group_service.dart`；再查项目既有记录，`交接待办.md:331` 与 06 号计划 `:653` 明确记载同一用例、同一机制：`_pendingOps` 持久化后 `legacyCreateFolderAt` 因大小写冲突抛错，`_requireReadyForWrite` 以 `LocalFavoriteGroupBusyException` 拒绝后续写入，弹窗停留、`result` 永不返回；决定性证据是文档已标注「用户裁决保留为已知未解」，故锁定为既有问题而非 44 号回归。
- 踩坑与「不要再走的路」：
  - ❌ 给收藏 tab 加常驻 Scaffold 或只设 `scaffoldMessengerKey`：前者改变布局/返回手势，后者无承载者仍会丢提示；触发条件＝收藏 tab 无 Scaffold 的既有结构。
  - ❌ 用 `App.globalContext` 调 `showOperationFeedback`：它是 Navigator 自身 context，祖先链没有根 Overlay，会抛 "No Overlay widget found"。
  - ❌ 改 `fromRow` 把 Komiic hash 归一为 8：会破坏服务端 API/导入导出/去重的 int type 契约，属反向高风险。
- 技术约束/铁律：
  - `FavoriteType` 按 `key` 比较；Komiic 落库 `'Komiic'.hashCode` 与运行期常量 `8` 不相等。【来源：实际读码与 43/44 计划既有结论】
  - 收藏 tab 子树无 Scaffold，`ScaffoldMessenger` 的 SnackBar 会被丢弃或被已下载页领走。【来源：踩坑归纳；`download_page.dart:751` 已证】
  - `String.hashCode` 同构建/同 SDK 稳定，但跨 SDK/平台可能不同，且存在哈希碰撞；本轮只在判定处缓冲，不把它升级为稳定持久键。【来源：43 审查结论】
- 模块职责演变：

  | 文件 | 原职责 | 本轮后职责 |
  |---|---|---|
  | `lib/foundation/local_favorites.dart` | 收藏数据与私有类型等价 | 新增公开 `isSameFavoriteSource`；`candidateDownloadIds` 增 Komiic 候选 |
  | `lib/pages/favorites/local_favorites.dart` | 收藏页 UI、打开、批量操作 | 打开映射补 Komiic；`_notify` 与收藏页提示统一 Overlay；绑定 `feedbackContext` |
  | `lib/foundation/local_favorites_update.dart` | 四源「更新信息」映射 | 六源映射（Komiic/Pixiv） |
  | `lib/pages/favorites/favorite_group_actions.dart` | 分组动作提示走 SnackBar | 改走 `showOperationFeedback` |
  | `lib/components/local_favorite_update_dialog.dart` | 更新信息说明文案四源 | 六源说明文案 |

- 残余风险/未验证假设：
  - 真机未验 → S1 实际跳转、S3 提示不串页、S2 登录态/章节选择器可能因平台/网络差异未覆盖；验证方式见 §7.3（debug/profile、保留数据、明确设备 ID）。
  - `'Komiic'.hashCode` 跨 SDK/跨平台不稳定与哈希碰撞风险仍在 → 若未来 SDK/平台变化，判定可能失效；需要时另立稳定 int 迁移计划。
  - `local_favorites.dart:1454` 未登录仍报「来源已停用」→ 用户可能误以为源被停用；需补「请先登录该来源」文案并在真机 S2 验证。
  - `test/local_favorite_batch_test.dart` 的已知红保持（与本轮无关），后续若修复分组服务需同步移除该已知红标注。
- 跨轮诊断模式（可选）：测试红先区分「本轮 diff 是否触及该调用链」，再查项目既有已知红清单（`交接待办.md` 与同轮计划），避免把既有问题误算成本轮回归。


---

## 验收回写（2026-12-02）

**用户确认验收通过**
- 用户于 2026-12-02 在本会话明确表示：相关待验收项 **全部验收通过**。
- 原计划中标注的「真机未验 / 桌面未验收 / 真机复验未做」各项，按用户确认关闭。
- 本计划状态由「部分完成」改为「已完成」。
- 遗留说明：自动化证据与执行回写保持原样，本段只记录用户验收结论，不重复执行细节。

---

## 10. 源打开候选链与双向降级（2026-12-11）

**性质：新增能力**（同属「本地收藏打开」主题，按 `AGENTS.md`「编号 = 主题」追加章节，不新开编号）。

> 覆盖范围：**收藏页 + 历史页**两条打开链路（用户 2026-12-11 明确要求一起做：先是「对应的打开问题，在 历史 里也能正常的打开吗」，追问后答「那就一起吧」）。历史侧入口 `lib/pages/history_open.dart`，文件头自述「背景见 044 计划」，与本主题同源。

### 10.1 问题

收藏条目点按只走**单一来源**、**失败即终止**，缺三件事：

1. **无降级**：`OpenFavoriteComicHelper.resolveOpenTarget`（`lib/pages/favorites/local_favorites.dart:589-618`）在 `_resolveCustomSource` 返回 `FavoriteOpenUnavailable` 时直接 return，**走不到内置源分支**。JS 源没装/停用 → 明明有同站点内置源也打不开。
2. **无反向降级**：内置源因 R18 开关关闭或手动停用时，不会改用同站点的 JS 源。
3. **无优先度**：同一站点同时存在内置与 JS 两种实现时，用户无法选择默认用哪个。

用户原话：

> 「js源没装的话可以降级到内置源，当然只有对应的内置源才有这个降级……而js源本身有的时候就依旧由js源处理」
> 「降级是可以相互的，当我们内置源未开的时候就使用js源，如果js源没装就是内置源兜底，如果内置源未打开并且js源也没装，就提示未打开」

### 10.2 方案

**A. 候选链**：按优先度列出全部候选（内置侧 + JS 侧），逐个尝试，全失败时合并原因。

**B. 优先度设置**：新增 `SourceOpenPriority { builtInFirst, jsFirst }`，**默认 `builtInFirst`**（内置源由本项目维护，接口变更能自行修复；JS 源依赖第三方作者更新）。设置项落在 **设置 → 本地收藏**（`lib/pages/settings/local_favorite_settings.dart`），占 **138 槽位**（`收藏与查询` 段 135–139 的预留槽，转正后 4 活 + 1 预留，段内合计不变）。

**C. 站点等价判定**：只认 `ComicSource.builtIn` 的 **6 个真实实现**（`picacg` / `ehentai` / `jm` / `nhentai` / `komiic` / `pixiv`）。`hitomi` / `htManga` / `copyManga` 只有遗留枚举值、**没有内置实现**，不生成内置候选。
- ⚠️ **不新增别名表**：`sourceKeyOf(favorite, 7)` 返回 `copy_manga`（不是 `copyManga`，见 `_buildFavoriteLegacyTable`），与 JS 源 `custom_js_copy_manga` 归一后本就相等，天然能打开 Pica 原项目导入的拷贝漫画收藏。
- ⚠️ **必须小写归一**：`sourceKeyOf(favorite, 8)` 返回 `Komiic`（大写 K），JS 源归一后是 `komiic`，裸 `==` 会让 Komiic 双向降级永远失败。

**D. R18 降级成功后仍要提示**：内置源因 R18 关闭不可用、改用 JS 源成功打开时，**依旧提示「R18 开关未打开」**（用户明确要求）。原因：R18 开关影响的不只是能否打开，还影响内容可见性。
- ⚠️ 提示必须在**新路由内**投递：收藏页 `feedbackContext` 绑定在收藏路由上，push 后该路由不再 `isCurrent`，`operation_feedback` 宿主会在约 100ms 内 dispose 且被新路由盖住 —— push 前/后直接 `_notify` 都看不见。方案：`FavoriteOpenOnline` 增加 `notice` 字段，新路由首帧后经 `showOperationFeedback(..., status: partial)` 投递。

**E. 前置依赖：`type → 源标识` 持久化索引**（另见 69 号文档同轮章节）
`type` 是 `key.hashCode`、**不可逆**；现有反查只遍历 `JsSources.installedSourceNames`（`comic_source_type_registry.dart:412-421`），源一卸载就永久反查不出 key，候选链因此拿不到「该降到哪个内置源」。需持久化索引补这一级。

**F. 历史侧（`lib/pages/history_open.dart`）同样接入**

历史侧现状与收藏侧缺陷同源，且多一处独有缺陷：

| 位置 | 现状 | 问题 |
|---|---|---|
| `decideHistoryOpenTarget` L201-203 | `type == hitomi \|\| htmanga` → 直接返回「本版本没有该来源」 | ⚠️ **硬编码拒绝**：装了对应 JS 源也永远打不开 |
| L220-225 | `source == null` → 「未找到该漫画的在线来源」 | 不降级 |
| L226-230 | `!source.isEnabled` → 「已停用」 | 不降级；且**完全不判 R18** |

要求：
1. **候选链核心按 `SourceTypeDomain` 参数化**，收藏/历史共用同一实现
2. **删掉 hitomi/htmanga 硬编码拒绝** → 走候选链；未装源时提示「JS 源「hitomi」未安装」，比原文案准确
3. **保留 localAlbum 的「已不在资料库」**（不是真实源，不进候选链）
4. `normalizeHistoryOnlineId(source.key, raw)` 与 `_idUnavailableReason` **保持逐候选调用**（各源 id 归一规则不同）
5. **`decideHistoryOpenAction`（052「怎么去」层）一行不改** —— 文件头注明 044 层与 052 层职责边界不可混用
6. 优先度设置**两边共用同一个 138 槽位**，不新增第二个设置项

⚠️ **type 域差异（最易出错处）**：
```dart
收藏: 0:picacg 1:ehentai 2:jm 3:hitomi 4:htManga 6:nhentai 7:copyManga 8:komiic 9:pixiv
历史: 0:picacg 1:ehentai 2:jm 3:hitomi 4:htmanga 5:nhentai 6:other 7:localAlbum 8:pixiv
```
同一数字两边含义不同（收藏 `8`=komiic，历史 `8`=pixiv；收藏 `6`=nhentai，历史 `6`=other）。**历史侧没有 komiic**，内置候选只有 5 个（picacg/ehentai/jm/nhentai/pixiv），**不是 6 个**。所有 registry 调用必须传对 domain。

### 10.3 验收

1. 只有内置候选 → 用内置打开；只有 JS 候选 → 用 JS 打开；两者都有 → 按优先度顺序尝试（默认内置先）。
2. **JS 源未装 + 有同站点内置源** → 降级内置打开成功。
3. **内置源因 R18 关闭 + 有同站点 JS 源** → 降级 JS 打开成功 **且** 提示含「R18」。
4. 内置 R18 关 + JS 未装 → 合并提示，指出是 R18 开关问题。
5. `hitomi` / `htManga` / `copyManga` / `wnacg` 类型 → 只有 JS 候选，无内置兜底（符合「只有对应内置源才有降级」）。
6. `sourceKeyOf(7) = copy_manga` → 能匹配 `custom_js_copy_manga`（Pica 原项目导入的拷贝漫画可打开）。
7. `Komiic` ↔ `komiic` 大小写差异下双向降级成立。
8. **零回归**：本地下载优先、Pixiv 特殊路径、声明式 `installationId` 校验三条一字不改。
9. `dart analyze lib` 0 问题；定向测试全绿。

**历史侧补充验收**：

10. 历史 hitomi/htmanga 条目 + 装了对应 JS 源 → **能打开**（回归硬编码缺陷）。
11. 历史 hitomi 条目 + 没装 JS 源 → 提示「JS 源未安装」类文案，不再是「本版本没有该来源」。
12. 历史 localAlbum 条目 → 仍「本地漫画已不在资料库」，不生成候选。
13. **历史侧 `type=8` 必须解释成 `pixiv`**（不是 komiic）—— 最易被收藏域逻辑污染，必须有断言。
14. 历史侧 R18 关闭 + 有 JS 源 → 降级 JS 打开。
15. `decideHistoryOpenAction` 的三档行为、`HistoryOpenLocal` 的 position/hint 逻辑一字不改。
16. 优先度设置对两条链路同时生效。

### 10.4 哈希判据必须保留原始大小写（2026-12-11 实现中修）

**问题**：`source_open_candidates.dart` 的 `_sourceDeclaresType` 初版用 `siteKeyOfSourceKey(source.key)` 算哈希，而该函数会 `toLowerCase`。落库 type 用的是**源声明的原始大小写 key**，因此大写 key 的源全部匹配失败。

实测（`ManHuaGui`，真实源 key 确为大写）：

```
type='custom_ManHuaGui'.hashCode  → 候选 1 个，但 unavailableReason='JS 源「ManHuaGui」未安装'
type='custom_manhuagui'.hashCode  → 可用（小写对照）
```

**后果**：装了 `ManHuaGui` / `Komiic` 这类源的用户，从 venera 导入的对应收藏与历史**打不开**，且误报「JS 源未安装」。

**根因**：同一函数承担了两种语义，二者对大小写的要求相反：

| 用途 | 函数 | 大小写 |
|---|---|---|
| 判断「两个源是否同一站点」（候选配对） | `siteKeyOfSourceKey` | **必须小写**（`Komiic` ≡ `komiic`） |
| 判断「这个 type 是不是该源产生的」（哈希比较） | `bareSourceKeyOfSourceKey` | **必须原样** |

**修复**：
1. 新增 `bareSourceKeyOfSourceKey(sourceKey)`：剥 `custom_js_` / `custom_` 前缀，**保留原始大小写**；
2. `siteKeyOfSourceKey` 改为 `bareSourceKeyOfSourceKey(...).toLowerCase()`，站点配对口径零变化；
3. `_sourceDeclaresType` 改用 `bare` 算哈希，并**保留第四条 `bare.hashCode == typeValue`**：
   - 理由：`storageTypeOf` 在源已装时会把导入形态归一成 `'<裸key>'.hashCode` 落库（69 号文档要求）。删掉这条会让大写源的 venera 导入收藏仍然打不开（实测该形态修复前 0 候选）。
4. 两条打开链路已无本地副本，均走本文件唯一实现，**不存在判据漂移**。

**测试**：收藏候选链 20 → **24**（新增 4 例：`custom_ManHuaGui` 导入形态 / `custom_js_ManHuaGui` 运行期 / 裸 key 哈希 / `Komiic`↔`komiic` 交叉 + 站点等价）；历史候选链 10 → **11**（大写对照 1 例）。