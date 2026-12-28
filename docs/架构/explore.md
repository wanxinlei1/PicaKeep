# 探索页与来源分页器

> 核实日期：2026-11-12。范围：`ExplorePage`、`ExploreSourcePager` 的会话选择、预览与落定、保活与手势边界。
> 只写已核真实实现与已通过的门槛；**截图 QA、真实源、设备与 profile 均未验**。

## 1. 组成与当前冻结件

| 文件 | 职责 | 当前 hash（前 8 位） |
|---|---|---|
| `lib/pages/explore/explore_page.dart` | 页面：源/内部页签选择、会话状态、`_markVisited`、`_paneFor` | `37BDB5F9`（1990 行） |
| `lib/pages/explore/explore_source_pager.dart` | 横向来源分页器：slot、保活、邻页可见上报、手势 | `C5963486`（692 行） |
| `test/explore/explore_page_test.dart` | 正式页面测试 | `EB2D2F57`（2274 行） |
| `test/explore/explore_source_pager_test.dart` | 正式分页器测试 | `384D57E0`（599 行） |

四个文件共同构成 E 的冻结 gate；未列入的文件不属于该 gate。

## 2. 会话状态：`sessionSourceKey` / `sessionKind`

- 会话选择由**库级顶层字段** `_sessionSourceKey`（`String?`）/ `_sessionKind`（`ExploreTabKind`，默认 `recommend`）承载（`explore_page.dart:57-58`）。
- ⚠️ 这两个字段是**库级顶层的非 `State` 字段**（声明位置在 `class ExplorePage` 之前，`:57-58` vs `:60`），**不是 `_ExplorePageState` 的成员**——正因如此，页面 State 重建后仍保留"上次选中的源/内部页签"，而不是回到默认。**不要写成「页面持有」**。
- `_sourceKinds`（`Map<String, ExploreTabKind>`，`:69`）是**每源已落定的页签**；`_kind`（`:75`）是当前 pane 的实时值。

## 3. 邻页预览不向 `_sourceKinds` 承诺

- `_markVisited(sourceKey)`（`:237`）只做"实体化/邻页预取"的记账，**不写 `_sourceKinds`**。
- 语义边界：**实体化 / 邻页预取 ≠ 选择**。用户只是滑到邻页预览时，不得把"当前源的页签"冒充成"该源记住的页签"。
- 真实选择（点源页签 / 切内部页签）才 `commit`：`_selectSource` 用 `putIfAbsent` 落定（`:214-216`），`_selectKind` 写当前源（`:194-195`）。

## 4. cached preview pane 可复用 kind

- `_paneFor` 在预览期**可复用已建 pane 的 `cached.kind`**，避免"隔壁切到分类"时把未被选中的预览 pane 重建成分类、白拉一次目录。
- 首次物化才用 `_storedKind(descriptor)` 推导。
- **不修改** `_selectSource` 的 `putIfAbsent` 语义：已明确选择过的页签不被覆盖。

## 5. 分页器：稳定 slot key / 保活 / 邻页可见 / 手势

- **稳定 slot key**：每个来源页以 `ValueKey<String>(source.sourceKey)` 标识（`explore_source_pager.dart:308`），滑动换序不换 key，避免 State 误复用。**该 key 是 sourceKey，不是物理 index**，不要改成下标。
- **保活**：非相邻来源页由保活槽保留其 `Element`（**不 destroy**），因此状态与滚动位置得以延续；但**隐藏页不再驱动动画帧**——帧由 tick 闸控制。
- **闸门职责分离**（`_SourcePageSlotState.build`，`explore_source_pager.dart:677-689`）：`TickerMode.enabled = active || onstage`（**physical onstage** 与 **selected active** 是两个不同条件：过渡期邻页 onstage 但未 active，故 tick 开、交互关）；`ExcludeFocus` / `ExcludeSemantics` / `IgnorePointer` 三者取 `!active`（未选中即不响应点击、不抢焦点、不进读屏顺序）。**选择相关只由这 3 个闸表达，tick 只管帧。**
- **邻页可见上报**：`_handlePositionTick`（`:231`）在帧末判定邻页可见，回调 `onNeighborVisible(sourceKey)`（`:252`），由页面侧 `_markVisited` 接住。
- **手势（验收现象，勿称「four gate」）**：正式 `page_test` 里表现为四条硬断言——跟手不改写选择、过半松手只落一页且不重复请求、斜向拖动只滚列表 / 页签条只滚页签、横滑期间内容页不重复构建卡片。它们是**测试验收口径**，不是四个独立的实现闸门（实现闸门见上一条：tick 1 个 + 选择 3 个）。

## 6. 切工具栏不用 `scrollAll` 式 `ensureVisible`

- 工具栏在 `Stack` 的 `Positioned(top:0)` 浮层里，其祖先链上第一个 `Scrollable` 就是来源分页器的横向 `PageView`。
- 对工具栏控件调用 `tester.ensureVisible` 会沿祖先链把**外层横向 PageView 也滚一遍**（`Scrollable.ensureVisible` 的既定行为），`alignment: 0` 使右对齐胶囊产生约 0.7–0.87 页偏移，`PageScrollPhysics` 归位后触发 `ScrollEnd`，**真的换掉选中源**。
- 因此测试侧改为**可见性守卫**（`requireVisible`：命中恰好 1 且中心在窗口内，否则 `fail()`），**不再用 `ensureVisible` 扰 `PageView`**；`tapSourceTab` 的 `ensureVisible` 保留（它滚的是 `TabBar` 自身，不在 `PageView` 后代中）。
- **整文件上下文是门槛**：单 case 绿不算，必须正式两文件同命令、最好连续两轮。

## 7. 验收边界（2026-11-12）

- **已通过**：`B89` 正式两 suite **两轮各 `+59 ~1`、0 fail**（19.7 s / 19.9 s），`dart analyze` No issues；closure 7 文件 drift 0、无进程无 zz；**884 已读原始证据并只读收口 ⇒ E 自动化子集验收通过**。
- **未验**：`~1` 的 skip 是截图用例、`EXPLORE_QA_DIR` 为空 ⇒ **截图 QA 未验**；**provider 为 fake、真实源未验**；**设备与 profile 未验**。
- 结论：**不得写成视觉/性能验收通过**，也不得把 E 子集通过外推到整计划/G4/device/perf。

## 8. 相关文档

- 收藏与分组的数据层契约见 [favorites.md](favorites.md)。
- 封面与探索归属的耦合边界见 [covers.md](covers.md)。
- 本轮计划与验证窗口见 [06-计划-统一缓存体验优化与收藏分组.md](../计划/round-01/06-计划-统一缓存体验优化与收藏分组.md)。

## 9. 手动刷新与封面展示周期（2026-11-27）

Explore Overview 与列表下拉刷新、支持“从头刷新”的瀑布流入口均复用 `_load(manualRefresh: true)`；仅请求成功后推进 `presentationScopeKey`。这只让已显示封面的 ready overlay 重播 R1，host 的 `playedIds` 和数据集 `itemScopeKey` 保持不变，因此旧卡不重播整卡入场；新 ID 首次进入视口仍走正常入场。失败、错误重试、分页、收藏/下载通知与滚回不推进展示周期。当前仅有静态代码及测试断言核对，本轮页面回归等待共享文件编译修复，设备/profile 未验。详见 [16 号计划 §26](../计划/round-01/16-计划-封面显示动效落地.md)。

## 10. JS 自定义源的探索接入（2026-12-10）

> 核实日期：2026-12-10。范围：`foundation/explore/providers/js_explore_provider.dart`、`comic_source/js_source/explore_declaration.dart`、`JsSourceRecord.explorePages`、`ExploreBindings.syncJsSources`。真机未验。

**能力边界**：探索页现在同时消费三类 Provider —— 6 个内置源、声明式源（`DeclarativeExploreProvider`）、**JS 自定义源**（`JsExploreProvider`）。页面侧零改动：JS 源只是注册进同一个 `ExploreRegistry`，沿用「按源分 tab + 推荐/榜单/分类三页签 + 概览分区/列表续页」那套既有渲染。

**契约映射**（venera JS 侧 → 本仓）：

| venera `type` | 入参 | 返回 | 本仓 |
|---|---|---|---|
| `multiPartPage` | `null` | `[{title, comics}]` | `loadOverview` → 每 part 一个 `ExploreSection` |
| `singlePageWithMultiPart` | `null` | `{标题: comics[]}` | 同上（按返回形态解析，不一刀切） |
| `multiPageComicList` | 页码 / `loadNext` 令牌 | `{comics, maxPage?}` | `loadComics` + 续页 |
| `mixed` | 页码（首页 null） | `{data: [...], maxPage?}` | 首页概览；裸列表分区「查看更多」→ 同入口 page 2 起 |

**三个不变量（改这段代码时不得放宽）**：

1. **索引里只存 `{title, type}`**，绝不读 `load` / `loadNext` 函数本体：读到 Dart 侧是 `_JSFunction`，`jsonEncode` 会把整个源装不上（账号能力元信息踩过同一坑）。
2. **`explorePages` 三态**（`null` 未知 / `[]` 明确没有 / 非空已知）不可合并。`null` 时若能力位声明了 `explore` 就占位注册，首次打开补探并写回索引；写回成 `[]` 会把「解析不了」永久判成「没有」。
3. **`explore` 是数组**，调用必须走带下标的 eval（`globalThis.__jsSource.explore[i].load.call(globalThis.__jsSource, arg)`），不能用 `JsEngineHost.callPath` 的点号拼接。

**注册与失效**：冷启动在 `ExploreBindings.install()` 里同步注册（只读索引、不建引擎）；运行期导入/卸载由 `syncJsSources()` 在 `refreshContext()` 入口增量同步 —— 形态未变的 Provider **保持原实例**（`ExploreRegistry._loadForContext` 用 `identical` 判上下文变化），否则每次刷新都会把在途请求判成「账号或站点已变化」。`transformDescriptor` 的缓存键包含描述符形态，Provider 被替换（补探出真实页）后页面能看到新入口。

**未接**：分区 `viewMore` 不显示「查看更多」。venera 的 `category` / `categoryComics` 已由 [100 号计划](../计划/round-01/100-计划-JS源分类页接入.md) 接入（见 §11），JS 源现在有「分类」页签。详见 [98 号计划](../计划/round-01/98-计划-JS源探索页接入.md)。

## 11. JS 自定义源的分类页签（2026-12-10）

> 核实日期：2026-12-10。范围：`comic_source/js_source/category_declaration.dart`、`JsCategoryDeclaration` 系列模型、`JsSourceRecord.category`、`JsExploreProvider.loadDirectory/loadComics`、`ExploreBindings.syncJsSources`。真机未验。详见 [100 号计划](../计划/round-01/100-计划-JS源分类页接入.md)。

**页签怎么来的**：页面画「分类」页签只看 `descriptor.entriesOf(ExploreSectionKind.category).isNotEmpty`。`JsExploreProvider` 按 venera `category` 声明报三个入口 —— `js_category`（原生分类，`parts` 里非 search 分组）、`js_category_search`（`itemType:"search"` 分组，点开走 `search.load`）、`js_category_ranking`（`kind: ranking`，`categoryComics.ranking`）；面板按 kind 汇总所有 category 入口的目录，所以用户看到的是一个「分类」页签。**页面层一行未改**。

**契约映射**（venera `category` → 本仓）：

| venera | 本仓 |
|---|---|
| `category.parts[i]`（`fixed` / `random` / `dynamic`，`itemType: category \| search`） | `loadDirectory` 的 `ExploreCategoryGroup`；`random` 每次重新抽样，`dynamic` 用运行期条目 |
| 条目 `{label, category, param}` | `ExploreCategoryItem.route`：`value = category`、**`optionId = param`**（借这个槽透传，Registry/页面本来就原样透传） |
| `categoryComics.load(category, param, options, page)` | `loadComics`；`options` 按 `optionList` 组顺序编码，第一组吃用户选中、其余用默认值 |
| `categoryComics.ranking.load(option, page)` | `js_category_ranking` 入口的 `loadComics` |
| 返回 `{comics, maxPage}`（`maxPage: null` = 末页） | 统一对象解包；无 `maxPage` 时按「本页非空即继续」推断 |

**三个不变量（同 §10 的性质，不得放宽）**：

1. **安装期只读结构、不读函数、不调 `loader`**：`typeof part.loader === "function"` 只用来登记「这组是动态的」；函数值回到 Dart 会让索引 `jsonEncode` 抛错，`loader` 在安装期没有可信用户数据。
2. **`JsSourceRecord.category` 三态**（`null` 未知 / `none` 明确没有 / 非空已知）不可合并；`unknown` 或 `needsProbe` 时由运行期补探一次并写回索引，**动态分组条目落盘清空、保留 `dynamic` 标记**。
3. **静态解析必须跳过正则字面量**：真实源 `load` 里有带引号的正则，不跳过会让花括号配平提前收尾、整段 `optionList` 丢失（`ykmh` 实测），结果页会给源发空 args 而源里 `options[1].split()` 会直接抛错。

**已知边界**：结果页选项条是单值契约，多组 `optionList` 只有第一组可切（其余组用源默认值，多选组不暴露选项条）；`ehentai` 只有 ranking 没有 parts，所以只有「榜单」页签。真机未验。

## 12. 源 key 大小写不敏感（2026-12-11）

> 核实日期：2026-12-11。范围：`ExploreRegistry` 的 `_providers` 索引与公开查询、`sourceEnabled` 回调、续页令牌、`ExploreBindings.syncJsSources` / `refreshContext`。自动化已过，真机未验（并入 `交接待办.md` 第 126 项）。

**为什么需要**：`ComicSource` 的 key 由源作者决定，真实源里有 `Komiic` / `ManHuaGui`（注册后 `custom_js_Komiic` / `custom_js_ManHuaGui`）。曾因「`register` 存原始 key、`providerOf` 查归一化小写」导致 `providerOf` 恒 `null`，`explore_page.dart` 的 `registry.providerOf(key)!` 抛空 → release 包整页灰屏。现固定为**内部归一化、对外原始**：

- **内部**：唯一入口 `ExploreRegistry._normalizeKey`（`trim().toLowerCase()`）只用于 `_providers` 索引键与续页令牌比较；`providerOf` / `describe` / `hasSource` / `unregister` / `validate` / `listSourceStates` 对任意大小写都命中同一 Provider。`providerKeys` 返回归一化索引键，`syncJsSources` 的 `desired` 与它同口径（`JsExploreProvider.sourceKey` 字段仍原始）。
- **对外一律原始 key**：描述符 `sourceKey`、`sourceEnabled` 回调（内部 `ComicSource.find` 精确匹配）、`contextFingerprints`（比对结果经 `refreshContext()` 返回给结果页与 `widget.sourceKey` 比较）、快照 ID / 安装索引。
- **页面层**继续传 `descriptor.sourceKey`，不得自行 `toLowerCase()`；也不要给续页令牌/快照补大小写转换 —— 注册表已做大小写不敏感比较。
- **防回归**：`test/explore/core/explore_registry_test.dart` 的「key 大小写归一化（探索页灰屏回归）」组逐行复现了页面身份循环；`test/js_explore_provider_test.dart` 覆盖 `Komiic` 的注册/增量同步幂等与 `refreshContext` 原始 key。



