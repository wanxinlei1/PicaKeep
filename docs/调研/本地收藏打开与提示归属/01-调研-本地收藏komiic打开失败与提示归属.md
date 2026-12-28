# 01 调研 本地收藏 Komiic 打开失败、多选「更多操作」失效与提示归属错误

涵盖: 本地收藏页（收藏 tab → 夹内容）中 Komiic 条目点按/阅读打不开的原因、多选态「更多操作」三项命令对 Komiic 的实际可用性、以及失败提示不显示在收藏页而显示在「已下载」页的提示归属根因。含影响面（内置源 / 声明式源 / 图片收藏 / 远程库）与修复方向候选（不含实现）。
状态: 已完成（参考、非执行）
创建时间: 2026-12-02 01:05
最后修改: 2026-12-02 01:38
作者: r4-favorites-kom（只读调研子代理，受 lead 委派）
关联: 后续计划将落在 `docs/计划/round-01/44-计划-本地收藏kom打开与提示归属修复.md`（43 已留给「收藏页调研核验」审查文档）；独立复核见 `docs/计划/round-01/43-审查-调研核验-本地收藏komiic打开与提示归属.md`（本文件已按其 §4 S1–S6 订正）。本文只做证据与方向，不构成执行依据；修复前请先复核本文 §11 的未确认项。
证据基线: 用户提供 3 张截图（图 1/2/3，见 §2）；当前工作树 HEAD `c659c0e`（`main`，读取时另含与本主题无关的未提交改动）；Flutter SDK `E:\SDK\flutter_windows_3.38.5-stable`（仅用于核对 `ScaffoldMessenger` / `Scaffold` 的真实行为）。

> 本文所有结论按三档标注：`【事实】`＝我实际读到的代码/注释/截图/SDK 源码；`【推断】`＝由事实推导、但未在真机或日志上直接观测；`【未确认】`＝需要设备、日志、数据库或用户澄清才能判定。行号均为本次实际读取所得，不引用二手转述。

---

## 0. 结论速览

| # | 结论 | 置信度 | 核心证据 |
|---|---|---|---|
| C1 | 本地收藏点按 Komiic 条目**不会打开任何页面**，只发出 `FavoriteOpenUnavailable` 提示；原因是 `resolveOnlineTargetSpec` / `buildOnlineComicPage` 根本没有登记 Komiic（Komiic 无网络层是第十八轮之前的旧假设）。 | 【事实】 | `lib/pages/favorites/local_favorites.dart:109-155`、`:158-165`、`:478-492` |
| C2 | 该提示**不可能显示在收藏 tab 上**：收藏 tab 的组件树里没有任何 `Scaffold`，而 `_notify` 走的是 MaterialApp 根 `ScaffoldMessenger`；根 messenger 只能把 SnackBar 挂到已注册的 `Scaffold` 上。 | 【事实】 | `local_favorites.dart:497-512`；`main_favorites_page.dart:2834-2939`；`main_page.dart:307-369`；`components/navigation_bar.dart:218-221`；SDK `scaffold.dart:211-252` |
| C3 | 提示最后显示在「已下载」页，是「后来注册的 Scaffold 把队列里的 SnackBar 领走」：`DownloadPage` 内部有 `Scaffold`，注册时若队列中还有 SnackBar 就立即显示；不是收藏页与已下载页共享了同一个可见 Scaffold。 | 【事实】+【推断】 | `pages/download_page.dart:751`；SDK `scaffold.dart:211-222`、`:611-630`；`snack_bar.dart:29`（默认 4 秒） |
| C4 | 多选「更多操作」**面板本身是可打开的**（截图 2 已证明，工具栏按钮也不置灰）；对 Komiic 真正失效的是「下载选中」：准备阶段会失败，失败理由又走同一个丢失的提示通道，于是表现为「点了没反应」。 | 【事实】（面板/前置条件）+【推断】（用户观感） | `local_favorites.dart:1793-1857`、`:1881-1911`、`:1388-1514`、`:1530-1571` |
| C5 | Komiic 的「下载选中」失败还有一层更隐蔽的原因：从数据库读回的 Komiic 收藏 `type.key` 是 `'Komiic'.hashCode`，而代码里两处 Komiic 专有分支用 `comic.type == FavoriteType.komiic`（key=8）判断，持久化条目永远不相等，于是 Komiic 桥接分支走不到。 | 【事实】（代码路径）+【未确认】（设备 DB 实际值） | `lib/foundation/local_favorites.dart:55-65`、`:106-109`、`:215`、`:424-427`；`lib/foundation/local_favorites_comics.dart:14-27`；`lib/pages/favorites/local_favorites.dart:184`、`:236` |
| C6 | 「更新信息」对 Komiic 显示为「不支持」并非能力缺失（Komiic 源已实现 `loadComicInfo`），而是 `favoriteSourceKeyForType` 的 4 源映射没同步补进 Komiic（Pixiv 同样漏了）。 | 【事实】 | `lib/foundation/local_favorites_update.dart:54-76`、`:136-141`；`lib/comic_source/built_in/komiic.dart:139-151`（loadComicInfo）/ `:155`（comicPageBuilder）/ `:167`（idMatcher）；`lib/comic_source/built_in/pixiv.dart:141` |
| C7 | 影响「打开」的内置在线源只有 Komiic 一个（内置在线源共 6 个，其余 5 个都已登记）；hitomi / htManga / copyManga 只是历史下载类型、无在线源，现提示文案对它们成立。图片收藏与历史各自已有 Komiic 打开链路，不受此缺陷影响。 | 【事实】 | `lib/comic_source/comic_source.dart:124-125`；`lib/pages/image_favorites_open.dart:351-362`；`lib/pages/history_open.dart:188-189`、`:226-245` |

> 一句话：**「点不开」和「提示串页」是同一根因链上的两段；「更多操作不可用」是同一链加上 Komiic 类型判定/源映射未同步的第二、第三个漏点。** 三个子现象不需要三个独立 bug 解释。

---

## 1. 用户原文与需求理解

### 1.1 用户原文（逐字）

> 「有新的问题发现本地收藏的kom源没有办法点开多选操作的更多操作也随之不可用。点击的提示没有提示，提示到别的地方去了 提示到已下载去了。」

### 1.2 拆成三个子现象

| 编号 | 用户表述 | 收敛后的技术问题 |
|---|---|---|
| S1 | 「本地收藏的kom源没有办法点开」 | 在收藏 tab 的夹内容里点按 / 阅读（取决于设置 52 档）一个 Komiic 条目，不进入任何页面。 |
| S2 | 「多选操作的更多操作也随之不可用」 | 长按进入多选并选中该 Komiic 条目后，「更多操作」里的命令（下载选中 / 更新信息 / 导出清单）无法产生有效结果。 |
| S3 | 「点击的提示没有提示，提示到别的地方去了 提示到已下载去了」 | S1 产生的失败提示没有显示在当前（收藏）页，而是显示在「已下载」页。 |

### 1.3 需求理解

- 用户并不是在报「Komiic 源坏了」：Komiic 在线详情页、下载实现都在，图片收藏与历史记录里同源条目也能打开（见 §4.3）。用户报的是**收藏这个入口**的三处断点。
- S1 是主症状；S3 是同一个失败路径的反馈缺陷（它让 S1 看起来像「完全没反应」）；S2 是用户顺着 S1 继续操作时暴露的第二层问题（准备失败 + 反馈丢失 + 源映射未同步）。
- 需求应拆成三条可独立验收的行为：① 点 Komiic 收藏能进在线详情页；② 多选 Komiic 时「更多操作」的每一项要么给出可见结果、要么给出可见原因；③ 任何失败提示必须出现在触发它的那一页。

---

## 2. 证据基线与取证方法

### 2.1 用户截图（作为证据基线，不重复解释）

| 图 | 内容 | 本文用途 |
|---|---|---|
| 图 1 | 收藏页「默认-正常漫画」文件夹内有 Komiic 条目（标题如「TS年幼魔女與森林里的熊先生…」等） | 证明条目确实存在于收藏 tab 的夹内容，且 `type.name` 显示为 Komiic |
| 图 2 | 收藏页多选态「已选择 1 个项目」→ 点「更多操作」→ 面板展开：下载选中 / 更新信息 / 导出清单 | 证明 S2 不是「菜单打不开」；三项都渲染出来了（置灰状态无法从静态截图判定） |
| 图 3 | **已下载页**底部出现提示「该条目没有本地下载，且其来源暂不支持在线打开」 | 证明提示确实被发出、但落在了已下载页；该文案唯一来源是 `FavoriteOpenUnavailable` |

`【事实】` 图 3 文案与代码中的字面量逐字一致，见 `lib/pages/favorites/local_favorites.dart:487`（同文另有 `:492`）。图 1 的「Komiic」显示名来源见 `lib/foundation/local_favorites.dart:223-236`（含 `8: "Komiic"`）与 `:111-128`（对 hash type 的显示名兜底）。

### 2.2 取证边界（没有做什么）

- **没有**运行 `flutter` / `dart` / build / test / adb，**没有**改代码，**没有**读用户设备数据库；全部结论来自源码、SDK 源码、文档与截图。
- 因此「用户设备里的收藏行 `type` 到底是多少」「用户装的是 debug 还是 profile」「3 张截图是否同一次连续复现」属未确认项（见 §10）。
- 读取时工作树含他人未提交改动（如 `lib/comic_source/comic_source.dart`），本文行号以**读取当时的工作树**为准。

### 2.3 SDK 版本与被引用的 SDK 事实

`ScaffoldMessenger` / `Scaffold` 的真实语义按 Flutter 3.38.5 源码核对（这不是项目代码，但决定了「提示为什么落不到收藏页」）：

| 事实 | SDK 位置 |
|---|---|
| `ScaffoldMessenger` 由 `MaterialApp` 插在 `Navigator` **之上**（除非传 `scaffoldMessengerKey`，本项目没传） | `packages/flutter/lib/src/material/app.dart:1010-1045` |
| SnackBar「显示在所有已注册的 Scaffold 上；若同时有多个已注册 Scaffold，会同时在所有上显示」 | `.../material/scaffold.dart:249-252`（文档注释） |
| 新 Scaffold 注册时，若队列里已有 SnackBar，会立刻把它领走显示 | `.../material/scaffold.dart:211-222` |
| `showSnackBar` 的 debug 断言「当前至少有一个后代 Scaffold 可承载」**仅在根 messenger 的 `_scaffolds` 为空时**触发（AssertionError）；若点击时已有别的 Scaffold 注册则不会抛；profile/release 断言整体被裁掉 | `.../material/scaffold.dart:319-323` |
| SnackBar 计时器在 messenger 层启动：动画完成后才由 messenger 起 4 秒计时（messenger 位于所有路由之上，`ModalRoute.of` 为 null，因此计时器总会启动）；**即使没有任何 Scaffold 承载，到点也会超时移除**；默认展示时长 4 秒 | `.../material/scaffold.dart:611-630`；`.../material/snack_bar.dart:29`、`:290` |

---

## 3. Komiic 收藏条目的类型：`FavoriteType` 与持久化

### 3.1 `FavoriteType` 的取值

`lib/foundation/local_favorites.dart:203-243`：

| key | 值 | 名称 | 是否有在线源 |
|---|---|---|---|
| 0 | `picacg` | Picacg | 有 |
| 1 | `ehentai` | E-Hentai | 有 |
| 2 | `jm` | 禁漫 | 有 |
| 3 | `hitomi` | Hitomi | 无（仅历史下载类型） |
| 4 | `htManga` | 绅士漫画 | 无（仅历史下载类型） |
| 5 | —（空位，不可复用） | — | — |
| 6 | `nhentai` | NHentai | 有 |
| 7 | `copyManga` | 拷贝漫画 | 无（仅历史下载类型） |
| 8 | `komiic` | Komiic | **有**（第十八轮接入） |
| 9 | `pixiv` | Pixiv | 有 |

`【事实】` key=8 的 Komiic getter 在 `:215`；5 是空位、9 紧接 Komiic 的注释在 `:217-221`。内置在线源实际清单见 `lib/comic_source/comic_source.dart:124-125`（`picacg, jm, ehentai, nhentai, pixiv, komiic`）。

### 3.2 Komiic 收藏是怎么写进来的

两条写入路径都落在 `FavoriteType.komiic`：

1. **在线详情页的「本地收藏」**：`KomiicComicPageV2.onFavorite` 直接构造 `FavoriteItem(target: data.id, type: FavoriteType.komiic, ...)`（`lib/pages/online_comic/komiic_comic_page_v2.dart:299-306`）。target 是**裸作品 id**（无 `komiic` 前缀）。
2. **已下载 Komiic 条目转收藏**：`FavoriteItem.fromDownloadedItem` 的 `DownloadType.komiic` 分支 → target 取 `_customFavoriteTarget(comic)`，即 `comicId`（同样是裸 id），type 为 `FavoriteType.komiic`（`lib/foundation/local_favorites.dart:338-341`、`:373-386`）。

所以「收藏条目缺在线 ID」这个假设不成立：`KomiicComicPageV2` 的构造参数就是裸 id（`komiic_comic_page_v2.dart:39-42`），target 直接可用。`【事实】`

### 3.3 关键暗礁：持久化时 type 会被改写成 `'Komiic'.hashCode`

这是本次调研最重要的新发现之一，直接决定 §6 的多选行为。

1. `_preferredCustomFavoriteSourceKey` 的映射把 key=8 映射到源 key `'Komiic'`（`lib/foundation/local_favorites.dart:55-65`）。
2. `_preferredStorageTypeKey` 把「源 key 存在」的类型一律换成 `sourceKey.hashCode`（`:106-109`）。
3. 所有单条写入都走 `_insertComic`，写库前调用它（`lib/foundation/local_favorites_comics.dart:8-29`，尤其 `:14`、`:22`）。
4. 读回时 `FavoriteItem.fromRow` 原样 `FavoriteType(row["type"])`，**不做归一**（`lib/foundation/local_favorites.dart:424-433`）。

结论：**由本应用写入的 Komiic 收藏，落库 type 不是 8，而是 `'Komiic'.hashCode`；页面从库里读出来的 `comic.type == FavoriteType.komiic` 为 false。**

> S3 审查订正（hashCode 稳定性）：Dart `String.hashCode` 在**同一构建 / 同一 SDK 上稳定、跨进程重启不变**，所以「重启后 type 变」**不成立**——同一安装内该判定是**稳定复现**的，不是偶发。把 hashCode 当持久键的真正风险是：① **跨 SDK 版本 / 跨平台**（Dart VM 与 dart2js 等实现可能不同）取值可能不同；② 哈希碰撞可能把两个源 key 映射到同一 type。也就是说：本缺陷在单机上是确定性的（`8` 分支永远命中不到持久化条目），而隐患在于这个持久键本身脆弱。`【事实】`

`【事实】` 以上是写读链路的直接推导（4 处代码均实读）。`【未确认】` 用户设备 DB 里的实际值——但从 UI 新增的条目只可能走 `_insertComic`，没有第二条插入路径（`grep insert into` 仅命中 `local_favorites_comics.dart:16` 与复制/恢复的 raw-row 插入 `local_favorites.dart:1130`、`local_favorites_query.dart:68`，后者也先经 `_insertComic` 归一）。原始 PicaComic 旧库导入的条目可能是 8 或 hash，两者被查询层等价处理（`:75-93`），但**页面层的 `== FavoriteType.komiic` 只认 8**。

影响（均在 §6 展开）：
- `lib/pages/favorites/local_favorites.dart:184`（批量目标解析）与 `:236`（Komiic 批量桥接分支）对持久化条目恒为 false；
- 未来的「补 Komiic 打开映射」如果同样写成 `comic.type == FavoriteType.komiic`，会踩同一个坑；
- 任何依赖 `favoriteSourceKeyForType(comic.type.key)` 的功能（§6.4 更新信息）也拿不到 Komiic。

### 3.4 `resolveOnlineTargetSpec` 支持哪些 type、为什么 Komiic 返回 null

`lib/pages/favorites/local_favorites.dart:109-155`（纯函数，带单测）：

| type | 是否支持 | 需要的 target 形态 |
|---|---|---|
| jm | 支持 | 纯数字（可带历史 `jm` 前缀；`extractJmNumericId`，`foundation/favorite_source_id.dart:16-23`） |
| nhentai | 支持 | 纯数字（可带 `nhentai` 前缀；`favorite_source_id.dart:26-33`） |
| pixiv | 支持 | 纯数字（可带 `pixiv` 前缀；`:120-125`） |
| picacg | 支持 | 原样 ObjectId（`:126-128`） |
| ehentai | 支持 | 完整 `https://e-hentai.org/g/<gid>/<token>` 链接（`:129-152`） |
| **komiic** | **不支持 → 返回 null** | 落到末尾统一返回 null |
| hitomi / htManga / copyManga / 自定义源 | 不支持 → 返回 null | 旧注释写「项目内无网络层」 |

返回 null 的注释原文（`:153-154`）：

```dart
// hitomi / htmanga / copyManga / komiic / 自定义源：项目内无网络层。
return null;
```

`buildOnlineComicPage` 同样只登记 5 个源，Komiic 落到 `return null`（`:158-165`）。

`【事实】` 该行为还被单测**显式锁定**：`test/local_favorite_cover_open_test.dart:77-82` 断言 `resolveOnlineTargetSpec('123', FavoriteType(8))` 为 null（测试标题「无网络层的源一律不可用」，是第十八轮之前的口径）。修复方向 a) 必须同步改这条测试。

---

## 4. 在线 Komiic 页面已存在，为什么收藏页不接它

### 4.1 能力早就在，只差登记

| 能力 | 位置 | 状态 |
|---|---|---|
| 在线详情页 | `lib/pages/online_comic/komiic_comic_page_v2.dart:39-53`（`KomiicComicPageV2(comicId)`，`loadData` 直接 `KomiicNetwork().getComicInfo`） | 已有 |
| 源侧页面构造器 | `lib/comic_source/built_in/komiic.dart:155`（`comicPageBuilder: (comic) => KomiicComicPageV2(comic.id)`） | 已有 |
| 源侧详情加载 | `komiic.dart:139-151`（`favoriteData.loadComicInfo`） | 已有（但更新信息映射没接，见 §6.4） |
| ID 形态 | `komiic.dart:167`（`idMatcher: RegExp(r'^(?:komiic)?\d+$', caseSensitive: false)`） | 已有；裸 id 与 `komiic` 前缀均可 |
| 历史记录打开 | `lib/pages/history_open.dart:217-245`（统一走 `comicPageBuilder`，注释 `:188-189` 明确「内置/自定义在线源统一走 comicPageBuilder，禁止按 type.value 手写 switch」） | 已支持 |
| 图片收藏打开 | `lib/pages/image_favorites_open.dart:206-222`（sourceKey→FavoriteType 含 komiic）、`:351-362`（komiic 专门分支，调 `KomiicComicPageV2`，裸 id 归一在 `:267-289`） | 已支持 |

即「缺映射」：不是缺页面、缺网络能力，也不是缺 ID。

### 4.2 代码自己写明了「尚未登记」

批量下载入口为 Komiic 单独打了补丁，并在注释里承认普通点击路由没接（`lib/pages/favorites/local_favorites.dart:183-198`、`:235-244`）：

```dart
// Komiic 有在线详情与下载实现，但旧收藏打开解析器尚未登记该来源；
// 批量下载在本入口单独桥接，不改变普通点击路由。
```

`【事实】` 这就是「为什么收藏页不接」的直接答案：**打开解析器（第十轮的四源实现）没跟上第十八轮的 Komiic 接入，只在一个后来新增的批量入口里做了局部绕过。**

### 4.3 排除「产品上就没打算接」

反证有三条，均实读：
1. 图片收藏对 Komiic 有专门打开分支（`image_favorites_open.dart:351-362`），且特意写了 id 归一 `_komiicRawId`（`:267-289`）；
2. 历史记录不按类型写死，统一用 `comicPageBuilder`（`history_open.dart:188-189`、`:226-245`），Komiic 历史因此能打开；
3. 本地搜索的封面解析已经把 key 8 映射到 `'Komiic'`（`lib/foundation/local_search_cover.dart:268-283`）。

`【事实】` 若产品上不打算接，不会在图片收藏与历史两个入口分别做 Komiic 专门适配。缺的是**收藏 tab 这一处**。

### 4.4 版本线索（解释「为什么会漏」）

`git log`（只读）：
- `512c9db`「V1.9.72 本地收藏网络来源条目恢复封面与打开链路…」＝四源打开解析器的来源；
- `4887b86`「接入 Pixiv 与 Komiic 两源…」＝Komiic/Pixiv 能力加入，晚于四源解析器；
- `bb53ca6`「收藏批量操作、导出与档位面板统一」＝`_resolveLocalFavoriteBatchTarget` / `_buildLocalFavoriteBatchPage` 与那条「尚未登记」注释的来源。

`【推断】` 时间顺序上，打开解析器先于 Komiic 接入定稿；Komiic 接入时补了历史/图片收藏/下载，却没有回头补收藏 tab 的 open resolver。与用户看到的现象一致。

---

## 5. S1 打开失败链路：点按 → 解析 → 只提示、不跳转

### 5.1 完整调用链（收藏 tab 内）

1. 卡片点按回调：`LocalFavoriteTile._handleTap`（`lib/pages/favorites/local_favorites.dart:1048-1059`）。
   - 先问外部 `onTap`（`ComicsPageView` 的网格回调 `:1998-2003`）：多选态切换选中并返回 true；非多选态 `widget.onClick` 未接线（`main_favorites_page.dart:2205-2214` 没传 `onClick`）→ 返回 false。
   - 按设置 52（是否「点击即读」）决定走 `_read()` 还是 `_openComic()`（`:1054-1058`）。
2. 两条路最终都进 `OpenFavoriteComicHelper.read` / `.open`（`:755-759`、`:515-562`、`:566-592`）。
3. 两者都调 `resolveOpenTarget`（`:443-495`）：
   - 先本地库/下载库找（`_resolveDownloadedItem`，`:419-441`）；
   - 再遍历 `custom_` 声明式源（`:453-477`，带安装身份校验）；
   - 最后 `resolveOnlineTargetSpec`（`:478`）；为 null → 返回 `FavoriteOpenUnavailable`（`:478-489`）；
   - 即使 spec 非空，`buildOnlineComicPage` 为 null 再返回 Unavailable（`:490-493`）。
4. Komiic 的路径：本地未命中（见下）→ 无 `custom_` 命中 → `resolveOnlineTargetSpec` 返回 null → Unavailable，reason 文案是 `:487`（因为 type 不在 jm/nh/picacg/eh/pixiv 五源列表里）。
5. `open` / `read` 对 `FavoriteOpenUnavailable` 的唯一处理是 `_notify(reason)`（`:556-557`、`:586-587`），**没有导航、没有对话框、没有其他 UI**。

`【事实】` 所以 S1「点不开」的准确描述是：**不跳页 + 提示被发到一个无法在收藏页显示的通道**，不是「App 吞掉了点击」。

> 补充：`open` 里 Pixiv 有专门的 `PixivDetailSession` 分支（`:522-549`），说明「多条目连续滚动详情」是按源特判的；Komiic 没有对应分支。`read` 对在线命中会 `App.pushInner(page)`（`:580-585`），Komiic 走不到。

### 5.2 「本地未命中」对 Komiic 是否成立（两种子情形）

本地命中查询用 `comic.candidateDownloadIds()`（`:449`、`:421`），候选由 `_buildFavoriteDownloadIdCandidates(target, type.key)` 生成（`lib/foundation/local_favorites.dart:147-200`）：

- 非 1/2/3/4/6/9 的类型走 default 分支 → `_addCustomFavoriteCandidates(target, _preferredCustomFavoriteSourceKey(type))`（`:194-197`、`:137-145`）；
- 对 Komiic（8 或 hash）→ 候选是 `target` 本身、`Komiic-<target>`、`copy_manga-<target>`、`ikmmh-<target>`、`baozi-<target>`；
- 而 Komiic 下载记录的 id 形态是 **`komiic{id}`（小写前缀、无连字符）**：`OnlineDownloadTask.taskId`（`lib/foundation/online_download_manager.dart:213-217`）、详情页下载候选（`komiic_comic_page_v2.dart:280-281`）、入队去重候选（`online_download_manager.dart:1595-1601`）。

`【推断】` 若用户这条收藏**有本地下载**，它的下载记录 id 是 `komiic{id}`，不在上面的候选集合里（`Komiic-<target>` 只对历史记录形态有效，见 `online_download_manager.dart:1996-2000` 的续传候选），因此「本地优先」也可能命不中，仍然落到 Unavailable。这会让「已下载的 Komiic 收藏点开也失败」，属同一现象的第二种子情形。`【未确认】` 用户这批条目是否有本地下载（截图看不到「已下载」角标是否出现；角标逻辑同样依赖这份候选，见 `local_favorites.dart:694-709`）。

> 结论上不影响 S1 的根因判定：**即使本地命不中，只要补上在线打开映射，Komiic 收藏也能打开在线详情页**；候选补齐属「本地优先」体验修复，见方向 d。

---

## 6. S2 多选「更多操作」：逐项可用性

### 6.1 多选与面板本身

- 进入多选：长按卡片（`local_favorites.dart:2004-2011`）→ `_enterDownloadSelectionMode`（`:1357-1365`）→ 选中集合加入并立刻 `_prepareLocalBatchComic(comic)`（`:1364`）。
- 工具条 `_buildSelectionBar`（`:1793-1857`）：五个按钮（关闭 / 移动 / 复制 / 更多 / 删除）中，**「更多操作」按钮没有任何 enabled 条件**（`:1841-1846`），删除按钮仅在 0 选中时禁用（`:1847-1851`），移动/复制仅在 `_placing` 时禁用（`:1827-1840`）。
- 面板 `_showMoreActionsPanel`（`:1881-1941`）：只在锚点 `currentContext == null` 时早退（`:1928-1931`），不依赖选中项类型。
- `【事实】` 因此「更多操作」**面板一定能打开**，与截图 2 一致；「不可用」只可能出在面板项的执行结果。

### 6.2 三项的启用条件与执行路径

| 面板项 | 启用条件（原文） | 行号 | 点击后 |
|---|---|---|---|
| 下载选中 | `_batchDownloadSession.selectedCount > 0 && !_batchDownloadSession.isPreparing` | `local_favorites.dart:1891-1892` | `_downloadSelectedComics`（`:1530-1571`）→ `session.enqueueAll` → 成功项提示汇总，失败项汇总为一条 `notify` |
| 更新信息 | `_selectedNum > 0` | `:1898` | `_updateSelectedComics`（`:1638-1664`）→ `LocalFavoriteUpdateDialog` → 按源批量更新，结果用 `ScaffoldMessenger.of(context)` 提示（`:1654-1657`） |
| 导出清单 | `_selectedNum > 0 && !_batchDownloadSession.isPreparing` | `:1905-1909` | `_exportSelectedManifest`（`:1670-1686`）→ `buildLocalFavoriteExportRequests`，与在线解析无关 |

工具条上另有：删除（`:1847-1851`）、移动/复制（`:1827-1840`），三者的入口与来源解析无关；`【推断】` 其可用性（本次只追到入口 enabled 条件，未逐条进入执行体验证，见 §6.6 的同口径标注）。

### 6.3 「下载选中」对 Komiic 为什么失效（两层）

**第一层：Komiic 桥接分支被 type 判定绕过。**

- 选中时立刻准备：`_prepareLocalBatchComic`（`:1388-1514`）→ `_loadLocalFavoriteBatchDownloadPlan`（`:211-367`）。
- 该函数先 `resolveOpenTarget`（`:214`）：对 Komiic 无本地下载就是 `FavoriteOpenUnavailable`。
- 本意是走 Komiic 专用桥接（`:235-244`），但条件写的是 `comic.type == FavoriteType.komiic`（`:236`）；对从 DB 读回的条目（type=`'Komiic'.hashCode`，见 §3.3）为 false → 落到 `else if (target is FavoriteOpenUnavailable)`（`:245-246`）→ 抛 `_LocalFavoriteBatchDownloadSkip(target.reason)`。
- 准备失败被 session 记为 failed（`lib/foundation/batch_download_session.dart:374-399`，尤其 `:387-391`），同时本页 catch 里 `notify('${comic.name}：$message')`（`:1503-1511`）——**又一次走丢失的通道**。
- 此时 `selectedCount` 仍为 1（session 的 `selectedCount` 是条目数，不是可用条目数，`batch_download_session.dart:133`），`isPreparing` 变回 false（`:127-128`）→「下载选中」**重新变为可点**。
- 点击后 `enqueueAll` 对 failed 项直接产出失败结果（`batch_download_session.dart:291-293`），汇总提示 `notify(summary)`（`local_favorites.dart:1562-1567`）→ **仍然不可见**。
- `【推断】` 用户视角：点「下载选中」→ 无章节选择器、无提示、无下载 → 「不可用」。

**第二层：即使 type 判定修好，还有登录/停用门。**

桥接分支内会先 `page.loadData()`（`:299-312`），随后在 `_prepareLocalBatchComic` 里检查 `source.isEnabled` 与 `source.requiresLogin && !source.isLoggedIn`（`:1400-1405`）。Komiic 源 `requiresLogin` 默认 true（`lib/comic_source/comic_source.dart:80`），未登录会抛 `_LocalFavoriteBatchDownloadSkip('来源已停用，无法下载')`。`【事实】` 注意该文案把「未登录」误写成「已停用」，会误导排查。`【未确认】` 用户当时是否登录 Komiic。

`【事实】` 若这两层都满足（type 判定对、源启用且已登录），桥接本身是完整的：`KomiicComicPageV2` → `loadData` → 章节列表 → `enqueueKomiic`（`:299-312`），与在线详情页的下载按钮同一套实现。

### 6.4 「更新信息」对 Komiic 显示为不支持（第三层漏点）

`updateLocalFavoritesCardInfo` 的源映射（`lib/foundation/local_favorites_update.dart:54-76`）只认 `typeKey ∈ {0,1,2,6}`：

```dart
// 只映射有网络层、且实现了 FavoriteData.loadComicInfo 的四个源；其余来源
// （hitomi / htmanga / copymanga / komiic / 自定义源）没有详情能力……
```

`【事实】` 这条注释已经过时：Komiic 在 `lib/comic_source/built_in/komiic.dart:139-151` 实现了 `loadComicInfo`（标题/作者/标签/封面），Pixiv 也实现了（`lib/comic_source/built_in/pixiv.dart:141`）。但映射未同步：
- Komiic（8 或 hash）→ `default: return null` → `unsupported++`（`:136-141`）；
- Pixiv（9）同样漏掉；
- 全不支持时的文案：`这 N 条都不支持更新（仅支持 Picacg / 禁漫 / E-Hentai / NHentai）`（`:210-211`），弹窗前对话框也写死了同一范围（`lib/components/local_favorite_update_dialog.dart:76-80`）。
- 结果汇总提示用 `ScaffoldMessenger.of(context)`（`local_favorites.dart:1654-1657`），用的仍是收藏 tab 的 State context——同样受 §7 影响，**可能也不可见**。

`【推断】` 用户点「更新信息」会先看到进度框、随后什么也看不到（或看到「都不支持」一句），也会被归入「不可用」。

### 6.5 「导出清单」对 Komiic 可用（不受影响）

`buildLocalFavoriteExportRequests`（`lib/pages/favorites/favorite_export_adapter.dart:50-71`）先用 `candidateDownloadIds` 查本地命中；未命中则用收藏元数据构造 `_buildLocalFallbackRequest`（`:128-153`），内容源固定 `DownloadExportUnsupportedSource`，**不解析在线 ID、不发网络请求**。Komiic 条目的 `target`/`name`/`author`/`tags`/`type.name` 都齐（显示名对 hash type 由 `local_favorites.dart:111-128` 兜底），因此导出可用。

`【事实】` 面板打开时不依赖准备状态；导出动作本身也不依赖 `isPreparing`（虽然入口在准备中会置灰，`:1909`）。所以 S2 中「三项全灭」不成立，至少导出可用。

### 6.6 小结（S2 结论）

| 命令 | Komiic 实际结果 | 用户可见反馈 |
|---|---|---|
| 下载选中 | 准备失败（type 判定绕过 + 可能未登录/停用）；即使未登录也已算「失败」 | 无（失败提示丢失）→ 看起来「没用」 |
| 更新信息 | 走「不支持」分支（映射过时） | 对话框有范围说明；最终汇总提示可能丢失 |
| 导出清单 | 可用（仅清单，无内容） | 打开导出配置页 |
| 删除 / 移动 / 复制 | `【推断】` 可用（入口与来源解析无关；本次未逐条追到执行体） | 各自对话框/提示（未实测） |

#### 6.6.1 已能确认的部分（不需要再问用户）

| 判断项 | 结论 | 证据 |
|---|---|---|
| 「更多操作」**面板本身能否打开** | **能**。按钮无 enabled 条件、面板只在锚点 context 为空时早退；截图 2 已实证展开 | `local_favorites.dart:1841-1846`、`:1928-1931`、`:1881-1941`；图 2 |
| 三项中的「导出清单」 | **可用**。只读收藏元数据 + 可选本地命中，不解析在线 ID | `favorite_export_adapter.dart:50-71`、`:128-153` |
| 三项中的「下载选中」 | **对 Komiic 走失败路径**：准备阶段抛 `_LocalFavoriteBatchDownloadSkip`，失败汇总又走不可见的 `notify`；未登录时抛出的是误导文案「来源已停用」 | `local_favorites.dart:235-246`、`:1503-1511`、`:1530-1571`、`:1400-1405`；`batch_download_session.dart:291-293` |
| 三项中的「更新信息」 | **走「不支持」分支**（映射未含 Komiic/Pixiv），会给进度框与「仅支持四源」说明；最终汇总提示可能同样不可见 | `local_favorites_update.dart:54-76`、`:210-211`；`local_favorite_update_dialog.dart:76-80`；`local_favorites.dart:1654-1657` |
| 删除 / 移动 / 复制 | `【推断】` **可用**，与来源解析无关；仅核对到“入口可点 + 执行体与来源无关”（`_removeSelected` / `_placeSelectedTo`），**未逐条进入执行体验证**，故与「导出清单可用（事实）」分档标注 | `local_favorites.dart:1610-1635`、`:1707-1791`、`:1827-1840`、`:1847-1851` |

#### 6.6.2 「更多操作不可用」的两种可能及各自判定方法

| 可能 | 判定方法（照做即可区分） | 现有证据 |
|---|---|---|
| **A. 菜单本身打不开**：点「更多操作」后没有任何面板出现 | 观察点击后是否出现三项面板（下载选中/更新信息/导出清单）。若始终不出现，再查锚点：该按钮的 `_moreActionsAnchorKey.currentContext` 是否为空（只在按钮被卸载时才为空）。 | **已被截图 2 排除**：面板确实展开。`【事实】` 因此这不是用户这次遇到的现象（除非截图 2 与图 3 不是同一次复现，见 U4）。 |
| **B. 面板能开，但某项点了没反应**：菜单出现、点其中一项后无任何可见结果 | 保持同一多选态，**逐项分别点**并记录：① 点「下载选中」→ 是否弹章节选择器？是否出现「正在准备下载… / 正在提交下载…」浮层？是否出现任何 SnackBar？若都没出现，即落入 §6.3 的失败+提示丢失；② 点「更新信息」→ 是否弹更新进度对话框？是否看到「仅支持 Picacg / 禁漫 / E-Hentai / NHentai」？若看到，即映射未含 Komiic；③ 点「导出清单」→ 是否打开导出字段配置页？若打开，即该项可用。 | 代码支持 B 中的 ①（下载失败且提示丢失）与 ②（映射过时）；③ 按代码应可用。`【推断】` 用户大概率指 B①，但**具体点的是哪一项**仍需按上面三步记录一次才能定案（U6）。 |

`【推断】` 结合用户原话「更多操作也随之不可用」与截图 2（面板已开），最可能的解释是 B①：「下载选中」因准备失败 + 提示不可见，表现为点了没反应；其次才是 B②「更新信息说都不支持」。`【未确认】` 仅剩「用户实际点的是哪一项、当时是否登录 Komiic」——判定方法已在上表，不再作为无法收敛的模糊项。

---

## 7. S3 提示串到「已下载」页的根因

### 7.1 两页的结构与 messenger 归属

| 层级 | 收藏 tab | 已下载页 |
|---|---|---|
| 入口 | `MainPage._tabs` 中 `MainTabId.favorites` 的 tab（`lib/pages/main_page.dart:114-122`；可见下标随 AI tab 开关变化） | 「我」页卡片 `Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DownloadPage()))`（`lib/pages/me_page.dart:1077-1089`） |
| 是否有 `Scaffold` | **没有**。`MainPage.build` 返回 `NaviPane`（`main_page.dart:307-369`），tab 内容宿主 `MainPaneHost` 只做保活切换（`main_pane_host.dart:104-136`）；`MainFavoritesPage.build` 返回 `PopScope → LayoutBuilder → Stack`（`main_favorites_page.dart:2834-2939`），夹内容 `ComicsPageView` 也没有 Scaffold（`local_favorites.dart:1965-2051`） | **有**。`_DownloadPageState.build` 里 `Widget page = Scaffold(...)`（`lib/pages/download_page.dart:751`），外层再包 `PopScope`（`:803-825`） |
| 提示发起 | `OpenFavoriteComicHelper._notify`（`local_favorites.dart:497-512`）用 `App.globalContext` | — |

`App.globalContext` 是**根 Navigator 的 context**（`lib/foundation/app.dart:43-45`：`navigatorKey.currentContext`）。`MaterialApp` 没有传 `scaffoldMessengerKey`（`lib/main.dart:592-658`），所以 `ScaffoldMessenger.maybeOf(globalContext)` 拿到的是 **MaterialApp 级根 messenger**（SDK `material/app.dart:1010-1045` 证明它位于 Navigator 之上）。

`【事实】` 根 messenger 的语义不是「显示在当前页」，而是「显示在所有已注册的 Scaffold 上；注册晚的 Scaffold 会把队列里的 SnackBar 领走」（SDK `material/scaffold.dart:249-252`、`:211-222`）。

### 7.2 为什么提示不可能显示在收藏页

- 收藏 tab 子树内没有 `Scaffold` → 根 messenger 的 `_scaffolds` 里没有来自收藏页的承载者（这一条是**必然**，与构建模式无关）。
- **条件式（S1 订正）**：只有「点击时根 messenger 的 `_scaffolds` 为空」**且**「当前是 debug 构建」时，`showSnackBar` 的 `assert(_scaffolds.isNotEmpty)` 才会抛 AssertionError（SDK `scaffold.dart:319-323`）→ 提示根本不入队；异常被 `open` 的 catch 吞掉后再次 `_notify` 又抛（`local_favorites.dart:559-561`），最终成为未处理异步错误，用户什么也看不到。**若点击时已有别的 Scaffold 注册**（例如访问过 AI tab、或正处在某条含 Scaffold 的路由下），断言不会触发，直接走下一档（排队 + 计时）。`【事实】`
- debug 但已有 Scaffold / profile / release：断言被裁掉或未触发 → SnackBar 入队，动画完成后在 messenger 层起 4 秒计时（SDK `scaffold.dart:611-630`，默认时长见 `snack_bar.dart:29`）→ 因为没有任何收藏页 Scaffold，**看不见**；若期间有别的 Scaffold 注册（例如用户打开「已下载」页），它会立刻把队列里的 SnackBar 领走（SDK `scaffold.dart:211-222`）。
- 其他可能注册到根 messenger 的 Scaffold：AI tab（`lib/pages/ai/ai_page.dart:37`，默认关闭，`lib/base.dart:221`）与服务信息页（`lib/pages/service_info_page.dart:1399`、`:1915`，仅服务端模式）——这些 tab 若访问过会被 `MainPaneHost` 保活，但都不可见。注意：同为主 tab 的「我」页与「探索」页**也不构造 Scaffold**（见 §7.5 实测），所以它们不是潜在承载者；`【未确认】` 用户是否开过 AI tab（U7）、以及点击时 `_scaffolds` 是否为空（U10）。

项目代码自己也记录过同一个结论（`lib/components/navigation_bar.dart:218-221`）：

```dart
// 主 tab 树里没有 Scaffold，`ScaffoldMessenger.showSnackBar` 会被静默丢弃
// （SnackBar 需要 Scaffold 承载）。改用基于 OverlayEntry 的通用轻提示。
```

`【事实】` 这段注释正是「收藏 tab 上 SnackBar 不可用」的既有认知；`_notify` 的注释（`local_favorites.dart:499-502`）却假设「同一个 messenger ⇒ 会显示在当前页」，**这个假设是错的**：同一个 messenger 不等于同一个 Scaffold。

### 7.3 为什么最后出现在「已下载」页

`DownloadPage` 的 `Scaffold`（`download_page.dart:751`）在路由 pushed 时注册到根 messenger；其父链上没有别的 Scaffold（tab 页无 Scaffold），因此 `_isRoot(scaffold)` 为 true（SDK `scaffold.dart:242-245`），`_register` 里若 `_snackBars.isNotEmpty` 就调用 `_updateSnackBar()` 立刻显示（SDK `scaffold.dart:211-222`）。

计时机制（S5 补入，SDK `scaffold.dart:611-630`）：SnackBar 的入场动画完成后，由 **messenger 层**（位于所有路由之上，`ModalRoute.of` 为 null）启动 4 秒计时；到点调用 `hideCurrentSnackBar`，**与是否有 Scaffold 承载无关**——即使收藏页一直无 Scaffold，队列也会在约 4 秒后自动移除。因此「用户必须在约 4 秒内打开已下载页才能看到」从纯推断升为**可用 SDK 机制解释的推断**：`【事实】`（计时机制）+`【推断】`（用户实际时序）。`【未确认】` 若真机在明显晚于 4 秒后仍能看到该提示，需复查 U4（可能另有 Scaffold 在点击时已注册、或截图不是同一次连续复现）。

### 7.4 「提示归属错误」vs「用户点击时页面已切到已下载」

| 假设 | 需要的证据 | 现有证据是否支持 |
|---|---|---|
| A. 提示归属错误（根因） | 收藏页无 Scaffold；`_notify` 用根 messenger；根 messenger 只认已注册 Scaffold | **支持**：`main_favorites_page.dart:2834-2939` / `main_page.dart:307-369` 无 Scaffold；`local_favorites.dart:497-512`；SDK 语义；项目注释 `navigation_bar.dart:218-221` |
| B. 用户点击时页面已切到已下载 | 截图 1/2 显示点击发生在收藏页；若点击时已在已下载页，收藏页截图与「在收藏页点不开」的表述无法同时成立 | **不支持**：图 1/2 明确在收藏页；且已下载页没有收藏条目可点 |

`【事实】` 所以 B 可以排除为根因；A 是根因。用户随后「切到/打开已下载页」只是**让已排队的提示变得可见**的触发条件，不是原因。两者关系是：**归属错误（必然） + 后续打开含 Scaffold 的页面（可见条件）**。

### 7.5 影响范围不止 Komiic

`OpenFavoriteComicHelper.notify` 被收藏 tab 的大量操作复用（`grep` 命中 20+ 处），例如：复制到（`:819`）、批量下载失败（`:1508`、`:1566`）、移动/复制汇总（`:1732`、`:1772-1789`）、取消收藏失败（`:1042`）、复制全部（`:2710`）、以及 `open`/`read` 的失败（`:557`、`:560`、`:587`、`:590`）。**这些提示在收藏 tab 上全部走同一条不可显示通道**。

`【事实】`（S2 补入实测）主 tab 的其它页同样不构造 `Scaffold`：
- 「我」页 `build` 直接返回 `SizedBox.expand`（`lib/pages/me_page.dart:876-877`），文件内只有 `ScaffoldMessenger.of/maybeOf(...).showSnackBar` 调用（`:87`、`:92`、`:640`），无 `Scaffold(`；
- 「探索」页全文无 `Scaffold(`，只有 `ScaffoldMessenger` 调用（`lib/pages/explore/explore_page.dart:375-378`、`:1870`）。

这更强地佐证「主 tab 树无 Scaffold」，也说明这两页若从 tab 根 `showSnackBar` 亦踩同一缺陷——**缺陷属主 tab 树级，不是收藏页独有**。

`【事实】` 例外：从本地搜索进入的 `LocalFavoritesFolder` **有 Scaffold**（`local_favorites.dart:2305-2311`、`:2314-2316`），同一份代码在那条路由里提示能正常显示——这也解释了为什么此前没人发现：验证路径不同，行为不同（`交接待办.md:51` 第 14 条第 ③ 项「无法打开的条目能否**看到**提示」正是未端到端验证项）。

---

## 8. 影响面：只有 Komiic 吗？

### 8.1 「打开」能力：内置在线源里只有 Komiic 漏了

- 内置在线源共 6 个（`lib/comic_source/comic_source.dart:124-125`）：picacg / jm / ehentai / nhentai / pixiv / komiic。前 5 个在 `resolveOnlineTargetSpec` / `buildOnlineComicPage` 都有登记，**只有 Komiic 落到 null**。
- hitomi / htManga / copyManga 在 `FavoriteType` 里有 key，但 `ComicSource.builtIn` 里没有对应在线源，属历史下载类型；对它们的「来源暂不支持在线打开」文案（`:487`）成立。
- 声明式自定义源：在 `resolveOpenTarget` 的 `custom_` 循环里单独处理（`:453-477`，含安装身份/停用校验），不走 `resolveOnlineTargetSpec`；其失败提示同样走 §7 的丢失通道（这是提示问题，不是打开能力问题）。
- 图片收藏：`image_favorites_open.dart` 已有 Komiic 分支（`:351-362`），**不受影响**。
- 远程库收藏：`_RemoteFavoriteTile` 走远程客户端解析与本地 `ScaffoldMessenger.of(context)`（`main_favorites_page.dart:2987-3044`），**不经过** `OpenFavoriteComicHelper`，不属同一缺陷。顺带一提，该处注释 `:3034-3035` 声称「tile context 有 Scaffold 祖先、全局 root context 没有」——前半句在收藏 tab 里并不成立，属同源误解。
- 历史记录：统一 `comicPageBuilder`（`history_open.dart:188-189`、`:226-245`），Komiic 可用；但 `history_open.dart:171-177` 的 `_notify` 写法与收藏页完全同款，若历史页也处于无 Scaffold 的上下文，会有同一个提示缺陷（本次未验证历史页路由结构，`【未确认】`）。
- **主 tab 树级（S2 补入实测）**：除收藏页外，「我」页 `build` 返回 `SizedBox.expand`（`lib/pages/me_page.dart:876-877`；文件内只有 `ScaffoldMessenger` 调用 `:87`、`:92`、`:640`，无 `Scaffold(`）；「探索」页全文无 `Scaffold(`，只有 `ScaffoldMessenger` 调用（`lib/pages/explore/explore_page.dart:375-378`、`:1870`）。因此这两页若在主 tab 根上下文直接 `showSnackBar`，同样无承载者、踩同一缺陷。`【事实】`

### 8.2 「本地优先」候选：影响所有自定义源类型（含 Komiic）

`_addCustomFavoriteCandidates` 生成 `<sourceKey>-<target>`（`local_favorites.dart:137-145`）；对 Komiic，实际下载 id 是 `komiic<id>`（小写、无连字符）。于是「已下载的 Komiic 收藏」可能既命不中本地、又因 resolver 缺失而 Unavailable。`【推断】`+`【未确认】`（需 DB/真机）。同类风险也适用于 copyManga 等历史自定义源（id 形态是否为 `copy_manga-<id>` 未核对）。

### 8.3 「更新信息」：Komiic + Pixiv 两个源都漏

见 §6.4：映射只含 0/1/2/6，而 Pixiv（9）和 Komiic（8/hash）都已实现 `loadComicInfo`。这不是 Komiic 独有。

### 8.4 「提示归属」：收藏 tab 全局

见 §7.5：凡在收藏 tab 上调用 `OpenFavoriteComicHelper.notify` 的路径都受影响，与条目来源无关。也就是说**即使点的是 JM 条目且确实不可用**，用户在收藏 tab 上也看不到失败提示——只是 JM 正常情况能打开，用户没注意到。

---

## 9. 修复方向候选（只列方向，不写实现）

### 方向 a：为 Komiic 收藏补在线打开映射（接 `KomiicComicPageV2`）

- **做法要点**：在 `resolveOnlineTargetSpec`（`local_favorites.dart:109-155`）与 `buildOnlineComicPage`（`:158-165`）补 Komiic；target 归一可直接复用 `image_favorites_open.dart:267-289` 的 `_komiicRawId` 规则（剥 `komiic`/`Komiic-` 前缀），或按 `komiic.dart:167` 的 `idMatcher` 校验后原样使用；把 `_loadLocalFavoriteBatchDownloadPlan` 里 Komiic 专用的重复桥接（`:183-198`、`:235-244`）收敛到同一处，避免两套口径。
- **前置条件（必须先做，审查重点）**：必须先统一 Komiic 的 type 判定/口径（方向 d），否则即使新增 `type == FavoriteType.komiic`（key=8）分支，对从 DB 读回的持久化条目（type=`'Komiic'.hashCode`，见 §3.3）**仍然判定失败、表现为「改了却还是点不开」**。这是本调研最有价值的发现（C5/§3.3），在计划中应写成第一步，而不是与风险并列。
- **需要的数据**：现有 `FavoriteItem.target` 已足够（裸 id；历史形态可能带 `Komiic-` / `komiic` 前缀，需归一）。**不需要**新增在线 ID 字段。
- **收益**：S1 直接修复；S2 的「下载选中」在登录且源启用时随之恢复（因为桥接与打开共用解析）；「点 Komiic 收藏进在线详情」与图片收藏/历史行为一致。
- **风险**：① 若用 `comic.type == FavoriteType.komiic` 比较，会踩 §3.3 的 hash 坑，必须先处理类型等价判定（方向 d）；② 未登录/源停用时，打开的详情页会自行报错（页面已有错误态），需确认提示不丢；③ 旧单测 `test/local_favorite_cover_open_test.dart:77-82` 显式断言 Komiic 不可用，必须同步更新，否则 CI 会红；④ 非法 target（空/含非数字）必须拦在网络请求前，否则会拿坏 id 打服务端。
- **前提**：产品确认「本地收藏里的 Komiic 条目应能在线打开」——图片收藏与历史已这么做，本文认为这是既有意图（§4.3）。

### 方向 b：让失败提示显示在触发它的页面上

- **做法候选**（按侵入性从低到高）：
  1. `_notify` 改为使用项目已有的 Overlay 轻提示 `showOperationFeedback`（`lib/components/operation_feedback.dart:57-65`）或 `beginOperationFeedback`，找一个位于根 Overlay 之下的 context（页面自身 context，或 `App.mainNavigatorKey?.currentContext`）；项目在 `navigation_bar.dart:218-221` 已用同一理由改用 OverlayEntry。
  2. 在 MainPage tab 宿主里加一个常驻的 SnackBar 承载者（`ScaffoldMessenger` + 一个不做布局的 `Scaffold`），让收藏 tab 也有 Scaffold；需评估对 SafeArea/键盘/导航栏布局的影响。
  3. 给 `OpenFavoriteComicHelper.open/read/notify` 增加页面 `BuildContext` 参数，在点击回调处捕获并在 `mounted` 后使用；注意 `use_build_context_synchronously` 与页面已销毁。
  4. 仅设 `MaterialApp.scaffoldMessengerKey` **解决不了**：问题不是拿不到 messenger，而是没有 Scaffold 承载。
- **收益**：S3 修复，同时让收藏 tab 上所有 `notify`（复制/移动/批量下载/删除/取消收藏等）恢复可见；S2 的「点了没反应」会变成「有明确失败原因」。
- **风险**：① Overlay 轻提示与 SnackBar 是两套视觉/交互，需统一规范；② 传页面 context 会触碰大量现有静态调用点（20+ 处），异步后 context 失效风险高；③ 加常驻 Scaffold 会改变主 tab 布局与返回手势的基础结构，回归面最大；④ 提示文案本身（如「来源已停用」实为未登录）需要一并校正。
- **前提**：先决定「提示视觉沿用 SnackBar 还是切 Overlay」；本方向与方向 a 独立，可先落地以恢复所有反馈。

### 方向 c：「更多操作」可用性条件修正（不因单条不可解析而整组失效）

- **做法要点**：现在的置灰只由 `selectedCount` / `isPreparing` 决定（`local_favorites.dart:1891-1909`），但点击后的失败没有回显（§6.3）。可考虑：① 面板项保持可点，执行后把逐条失败原因放到对话框/结果页而非 SnackBar；② 在面板打开时展示「N 项准备失败」并允许重试准备（session 已有 `retryPreparation`，`batch_download_session.dart:186-203`）；③ 准备失败时不要静默把 `isPreparing` 回落成「可点但无效」，至少给出失败标记。
- **收益**：S2 从「不可用」变成「可用/明确不可用原因」；避免用户误以为功能坏了。
- **风险**：① 2026-11-29 用户已明确反对「下载准备中把整条工具栏置灰」（注释 `local_favorites.dart:1806-1812`），不能退回旧做法；② 失败项在 session 中保留待重试（`batch_download_session.dart:291-293`），改 UI 不能破坏重试语义；③ 若方向 b 未落地，任何更详细的失败提示仍然不可见。
- **前提**：方向 b（或等效提示通道）先落地，否则本方向收益为零。

### 方向 d（新增，建议与 a/c 一起评估）：统一「持久化 type」与「运行期 type」的判定

- **问题**：§3.3 的 hash 改写让 `comic.type == FavoriteType.komiic` 对持久化条目恒为 false；影响 `local_favorites.dart:184`、`:236`，也会影响 `favoriteSourceKeyForType`（若补 Komiic）与任何后续按 `type.key` 写死的分支。
- **方向**：在 foundation 层提供公开的类型等价判定（内部已有 `_equivalentFavoriteTypeKeys`，`local_favorites.dart:75-93`，但私有且同库不可被 `pages/` 调用），或在 `FavoriteItem.fromRow/fromJson` 读入时把 Komiic 规范化为 `FavoriteType.komiic`（需评估对写回/去重/幂等的影响）；页面层统一改用等价判定。
- **收益**：让已有的 Komiic 批量桥接真正生效；让「本地优先」候选、已下载角标、更新信息映射都有可用的 type 口径。
- **风险**：改动数据读口径属跨模块契约，必须回归收藏去重（`identity`/`comicExists`）、复制/移动、导入导出、AI 工具、服务器 API（`server_app_favorites.dart:483` 直接读 int type）；规范化读入可能改变写回值，需确认兼容。
- **前提（S3 订正）**：Dart `String.hashCode` 在同一构建 / 同一 SDK 上稳定、**跨重启不变**——「重启后 hash 变」**不成立**，真正风险是跨 SDK 版本 / 跨平台（VM vs dart2js）以及哈希碰撞。因此不必等「hash 会变」发生才修；只需先确认设备 DB 的实际 type 分布（本应用写入必为 hash，旧库导入可能同时存在 8 与 hash），再决定「读时归一」还是「判定处等价」。

### 方向 e（可选）：把「更新信息」的源映射补全（Komiic / Pixiv）

- **做法**：`favoriteSourceKeyForType`（`local_favorites_update.dart:59-72`）补 `8`（及 hash）→ `'komiic'`、`9` → `'pixiv'`；同步更新对话框文案（`local_favorite_update_dialog.dart:76-80`）与 `:210-211` 的汇总文案。
- **收益**：S2 的「更新信息」对 Komiic/Pixiv 变可用（两源都已有 `loadComicInfo`）。
- **风险**：Komiic 详情接口需登录/网络，失败会计入 `failed` 并会发起实际请求；Pixiv 同理；需要确认 `loadComicInfo` 对 target 形态（裸 id）的适配已由各源 `idMatcher`/解析函数保证。
- **前提**：方向 d 的类型口径先统一，否则 `8` 分支永远命中不到持久化条目。

---

## 10. 复现与验证建议（只列，不在本文执行）

1. **确认「点不开」与提示归属**（profile 构建，避免 debug 断言差异）：
   - 收藏 tab → 打开含 Komiic 条目的夹 → 点条目 → 观察 4 秒内是否出现提示、出现在哪一页；
   - 点完后立刻（<4 秒）切到「我 → 已下载」，观察提示是否在此出现；
   - 对照：本地搜索 → 进入同一个夹（`LocalFavoritesFolder` 有 Scaffold）→ 点同一 Komiic 条目，观察提示是否显示在该页。若两处行为不同，即证明「提示归属」而非「页面切走」。
2. **确认 type 实际值**：导出/查看收藏库该夹的表（`target, type`），核对 Komiic 行是 `8` 还是 `'Komiic'.hashCode`；同时核对是否有本地下载记录（id 是 `komiic<id>` 还是 `Komiic-<id>`）。
3. **确认多选三项（按 §6.6.2 表逐项判定）**：选中 Komiic 后分别点三项并记录——「下载选中」是否弹章节选择器 / 是否出现任何提示或「正在准备下载…」浮层闪过即消失；「更新信息」是否弹进度框、是否出现「仅支持四源」；「导出清单」是否打开导出字段配置页。三项结果拼起来即可判定用户说的是哪一项。
4. **确认构建模式与登录态**：debug/profile、Komiic 是否登录、Komiic 源是否启用。
5. 修复后的验收建议：点 Komiic 收藏能进 `KomiicComicPageV2` 且能读/下载；任何失败都在当前页可见；多选 Komiic 的「下载选中」在登录态下进入章节选择，未登录时给出「请先登录」而不是「来源已停用」。
6. 回归面：JM/NH/Picacg/EH/Pixiv 收藏的打开与提示必须不变；`test/local_favorite_cover_open_test.dart` 需按新口径更新。

---

## 11. 未确认清单

| # | 未确认项 | 为何无法确认 | 如何确认 |
|---|---|---|---|
| U1 | 用户设备里 Komiic 收藏行的 `type` 实际值（8 还是 hash） | 未读设备 DB；只能从写入路径推导 | 导出 `local_favorite` 库对应夹表 `select target,type` |
| U2 | 用户这批 Komiic 条目是否有本地下载 | 截图看不到角标是否出现；角标逻辑同样依赖候选 | 查下载记录/本地库；或看卡片是否有「已下载」角标 |
| U3 | 用户构建模式（debug/profile）——决定 `showSnackBar` 断言是否生效（**仅当 `_scaffolds` 为空时才有区别**，见 U10） | 未连设备 | 应用信息/安装包；`flutter build` 记录 |
| U4 | 三张截图是否同一次连续复现（尤其图 3 距点击的时间） | 静态截图无时序 | 录屏或日志时间戳；SnackBar 默认仅 4 秒 |
| U5 | 用户当时是否登录 Komiic、源是否启用 | 截图无账号态 | 询问用户或查 `komiic.data` |
| U6 | 「更多操作不可用」具体点的是哪一项（「菜单打不开」已被截图 2 排除；「面板三项」中导出可用、下载失败、更新不支持已由代码确认） | 截图只证明面板展开，未记录点击哪项及各步反馈 | 按 §6.6.2 表逐项点一次并记录：下载选中是否弹章节选择器/浮层/SnackBar；更新信息是否弹进度框与「仅支持四源」；导出清单是否打开配置页 |
| U7 | 用户是否开过 AI tab（决定点击时根 messenger 是否已有 Scaffold） | 截图无 | 设置检查 |
| U8 | 历史页 `_notify` 是否也踩同一无 Scaffold 问题 | 未核历史页路由结构 | 读历史页宿主结构或真机验证 |
| U9 | Komiic 未登录时 `getComicInfo` 是否也失败（影响「打开」还是仅「下载」） | 未跑网络；源码未证明匿名可读 | 真机未登录点 Komiic 在线详情 |
| U10 | **点击（发提示）时根 messenger 的 `_scaffolds` 是否为空**——为空 + debug ⇒ 断言抛错、提示不入队；不为空 ⇒ 断言不触发、排队后由后续 Scaffold 领走 | 静态截图与代码无法确定运行时的 Scaffold 注册表 | 真机 debug / profile 各复现一次：看 log 是否出现 `ScaffoldMessenger.showSnackBar was called, but there are currently no descendant Scaffolds`，并记录提示出现时机 |

---

## 附录 A 证据索引（文件:行号 → 支撑的结论）

| 证据 | 行号 | 支撑 |
|---|---|---|
| `lib/foundation/local_favorites.dart` | `203-243` | FavoriteType 全量取值、Komiic=8、Pixiv=9、5 空位 |
| 同上 | `55-65` / `106-109` | 8→`'Komiic'`→`hashCode` 的持久化改写 |
| 同上 | `424-433` | 读回不做类型归一 |
| 同上 | `137-145` / `147-200` | 下载 id 候选生成规则（Komiic 走 default） |
| 同上 | `338-341` / `373-386` | 已下载条目转收藏的 target/type |
| `lib/foundation/local_favorites_comics.dart` | `8-29` | 唯一单条写入路径，写库前归一 type |
| `lib/pages/favorites/local_favorites.dart` | `109-155` / `158-165` | 在线目标解析与页面构造只含 5 源 |
| 同上 | `443-495` | `resolveOpenTarget` 分支与两条 Unavailable 文案 |
| 同上 | `497-512` | `_notify` 走 `App.globalContext` + 根 messenger |
| 同上 | `515-562` / `566-592` | `open` / `read` 对 Unavailable 只提示 |
| 同上 | `1048-1059` / `1998-2012` | 点按链路（设置 52 决定 open/read） |
| 同上 | `183-198` / `235-244` | Komiic 批量桥接与「尚未登记」注释 |
| 同上 | `1388-1514` | 多选准备；`:1400-1405` 登录/停用门；`:1503-1511` 失败提示 |
| 同上 | `1530-1571` | 下载选中执行与汇总提示 |
| 同上 | `1638-1664` | 更新信息入口；`:1654-1657` 汇总用页面 context messenger |
| 同上 | `1670-1686` | 导出清单入口 |
| 同上 | `1793-1857` / `1841-1846` / `1847-1851` | 工具条按钮 enabled 条件 |
| 同上 | `1881-1941` | 更多操作面板与三项 enabled |
| 同上 | `1965-2051` | 夹内容组件树（无 Scaffold） |
| 同上 | `2305-2316` | `LocalFavoritesFolder` 有 Scaffold（反例） |
| `lib/pages/main_page.dart` | `307-369` | MainPage 无 Scaffold，只渲染 NaviPane |
| `lib/pages/main_pane_host.dart` | `104-136` | 主 tab 保活宿主，不含 Scaffold |
| `lib/pages/favorites/main_favorites_page.dart` | `2834-2939` | 收藏页 build 仅 PopScope+LayoutBuilder+Stack |
| 同上 | `2166-2224` | 内容区：本地视图 → `ComicsPageView`，不传 onClick |
| `lib/components/navigation_bar.dart` | `218-221` | 项目自述「主 tab 树里没有 Scaffold，SnackBar 会被静默丢弃」 |
| 同上 | `162-165` | 已下载页是 push 路由、canPop=true |
| `lib/pages/download_page.dart` | `751` / `803-825` | 已下载页有 Scaffold |
| `lib/pages/me_page.dart` | `1077-1089` | 已下载页从「我」页以 tab Navigator push；`:876-877` 该页 build 无 Scaffold |
| `lib/foundation/app.dart` | `43-45` / `349-356` | globalContext=根 Navigator；pushInner 用主 tab Navigator |
| `lib/main.dart` | `592-658` | MaterialApp 未设 scaffoldMessengerKey |
| `lib/foundation/local_favorites_update.dart` | `54-76` / `136-141` / `210-211` | 更新信息只支持 4 源；Komiic/Pixiv 未映射 |
| `lib/components/local_favorite_update_dialog.dart` | `76-80` | 对话框写死「仅支持四源」文案 |
| `lib/comic_source/built_in/komiic.dart` | `139-151`（loadComicInfo）/ `155`（comicPageBuilder）/ `167`（idMatcher） | Komiic 已有 loadComicInfo / comicPageBuilder / idMatcher |
| `lib/comic_source/built_in/pixiv.dart` | `141` | Pixiv 已有 loadComicInfo（映射同样漏） |
| `lib/comic_source/comic_source.dart` | `124-125` | 内置在线源恰为 6 个（含 Komiic） |
| `lib/comic_source/comic_source.dart` | `80` / `204-207` | requiresLogin 默认 true；isLoggedIn 由 token 判定 |
| `lib/pages/online_comic/komiic_comic_page_v2.dart` | `39-53` | 在线详情页构造与 loadData |
| 同上 | `299-306` | 本地收藏写入 target=裸 id、type=komiic |
| 同上 | `280-281` | 下载候选 id 为 `komiic{id}` |
| 同上 | `214-232` | 历史 type 用 `'Komiic'.hashCode`（大小写约定） |
| `lib/foundation/online_download_manager.dart` | `213-217` / `1595-1601` / `1996-2000` | Komiic 下载 id 形态与续传候选 |
| `lib/pages/image_favorites_open.dart` | `206-222` / `267-289` / `351-362` | 图片收藏的 Komiic 打开与 id 归一（对照实现） |
| `lib/pages/history_open.dart` | `188-189` / `217-245` / `171-177` | 历史统一 comicPageBuilder；同款 `_notify` |
| `lib/foundation/batch_download_session.dart` | `127-133` / `186-203` / `276-293` / `374-399` | selectedCount/isPreparing 语义；失败项保留待重试 |
| `lib/pages/favorites/favorite_export_adapter.dart` | `50-71` / `128-153` | 导出不依赖在线解析 |
| `test/local_favorite_cover_open_test.dart` | `77-82` | 单测锁定「Komiic 等无网络层」旧口径 |
| `lib/pages/ai/ai_page.dart` + `lib/base.dart` | `37` / `221` | AI tab 有 Scaffold 但默认关闭 |
| `交接待办.md` | `51` | 「无法打开的条目能否看到提示」此前未端到端验证 |
| SDK `material/app.dart` | `1010-1045` | ScaffoldMessenger 位于 Navigator 之上 |
| SDK `material/scaffold.dart` | `211-252` / `319-323` / `611-630` | 注册即领 SnackBar / `_scaffolds` 为空时的 debug 断言 / 动画完成后 messenger 层 4 秒计时 |
| SDK `material/snack_bar.dart` | `29` / `290` | 默认展示 4 秒 |

---

## 附录 B 与既有文档/待办的关系

- 本主题在 `docs/计划/round-01/` 下尚无对应计划；执行修复时按 lead 指定写入 `44-计划-本地收藏kom打开与提示归属修复.md`（43 已留给「收藏页调研核验」审查文档）。
- `交接待办.md:51`（第 14 条 ③）已记录「无法打开的条目能否看到提示」未验证——本次调研确认：**看不到**，且原因是结构性的（收藏 tab 无 Scaffold）。修复落地后该条应更新为已闭环并移出待办。
- 十号计划（本地收藏网络来源条目打开链路）的背景见 `docs/调研/` 下其它专题或 `docs/计划/round-01/` 对应文档；本文不迁移、不重写既有结论。

---

## 修订记录（按 43 审查 should-fix）

> 依据：`docs/计划/round-01/43-审查-调研核验-本地收藏komiic打开与提示归属.md` §4（S1–S6）与 §6（方向 a 的 must-fix 前置）。本次只订正调研文档，不改代码、不改变三条根因链与方向判定。

| 条目 | 订正内容 | 落点 |
|---|---|---|
| S1 | SDK 断言引用 `:314-322` → `:319-323`；「debug 下断言抛错、提示不入队」改为**条件式**（仅当根 messenger 的 `_scaffolds` 为空且为 debug 构建）；把「点击时 `_scaffolds` 是否为空 / 构建模式」并入未确认项（U3 扩写 + 新增 U10） | §2.3、§7.2、§11、附录 A |
| S2 | 补实测结论：「我」页（`me_page.dart:876-877`，无 `Scaffold(`，仅有 `ScaffoldMessenger` 调用 `:87/:92/:640`）与「探索」页（`explore_page.dart` 全文无 `Scaffold(`，只有 `ScaffoldMessenger` 调用 `:375-378/:1870`）均**不构造 Scaffold**；既更强佐证主 tab 树无 Scaffold，也说明这两页同样踩同一提示缺陷 | §7.5、§8.1 |
| S3 | 更正 hashCode 结论：同构建 / 同 SDK 稳定、**跨重启不变**；真正风险是跨 SDK 版本 / 跨平台（VM vs dart2js）与哈希碰撞；删去「重启后变」这一不成立说法，明确本缺陷在单机上是**确定性**的 | §3.3（新增订正块）、§9 方向 d 前提 |
| S4 | `komiic.dart` 引用拆明确：`139-151`（loadComicInfo）/ `155`（comicPageBuilder）/ `167`（idMatcher），避免整段被误读 | C6、§4.1、附录 A |
| S5 | 补 SDK `scaffold.dart:611-630` 计时机制：动画完成后 messenger 层起 4 秒计时，**无 Scaffold 也会超时移除**；把「4 秒内」从纯推断升级为可解释推断，并注明真机很晚仍可见需复查 U4 | §2.3、§7.2、§7.3 |
| S6 | 「删除 / 移动 / 复制 可用」改为 `【推断】`（只核对到入口可点 + 执行体与来源无关，未逐条进入执行体），与「导出可用（事实）」分档标注 | §6.2、§6.6、§6.6.1 |
| 方向 a 前置（审查 §6） | 显式写成**前置条件**：必须先处理 hash type 等价判定（方向 d），否则新增 key=8 分支对持久化条目仍失效，「改了却仍然点不开」 | §9 方向 a |
| 行号漂移（非审查条目） | 工作树含并行未提交改动，`me_page.dart`、`main_favorites_page.dart` 行号已位移；本次顺带校正正文直接引用的三处：`me_page` push → `1077-1089`、`main_favorites_page` build → `2834-2939`、远端 tile → `2987-3044`。其余行号仍以 2026-12-02 01:38 实读为准 | §7.1、§7.4、§8.1 |

结论不变：三条根因链（C1–C7）与方向 a/b/c 的判定不变；本次仅做精度订正。