# 收藏与分组（数据层）

> 核实日期：2026-11-12。范围：本地收藏库、组库（`LocalFavoriteGroupService`）、根/句柄生命周期、durable 导入交接与 settings 真源归属。
> 只写已核真实实现；**复制跨根排序、U 组件、F3/F4、worker next4 仍在写入/待审，未核不写**。证据窗口见文末。

## 1. 唯一写者与两库

`LocalFavoriteGroupService` 是收藏分组的**唯一写者**：组库、legacy 收藏库、待恢复索引与根/句柄生命周期都在这里汇合。结构操作要同时改两个物理库（legacy 的夹表 + 组库 bindings），因此**不能**用单库事务表达。

- 组库：`local_favorite_groups.db`，位于 `getCurrentManagedDataRoot()` 解析出的当前受管根（含 service override，解析点 `local_favorite_group_service.dart:697`）；**不使用 `roots.first`**，不写入原应用根。
- legacy 收藏库：`local_favorite.db`，主库路径见 `local_favorites.dart:837`（`managedDataFilePath(roots.first, 'local_favorite.db')`）、次库 `:845`；`LocalFavoritesManager` 为属主。**不要引用 `:560`**（该行现在是 `storageRootKey`/`isPrimary` 字段，不是路径）。
- 身份：legacy 夹**没有稳定 ID**，binding 以「**规范化物理根 + 夹名**」为身份（`local_favorite_group_service.dart:20` 附近的注释即此约定）；`storage_root_key` 用规范化物理受管根，同根在不同模式下保持同一身份。

## 2. 组标识与默认组

新建或重命名收藏夹前，先在将要写入的物理库用 SQLite `NOCASE` 校验表名冲突，再写 prepared 记录。既有条目和恢复证据仍按原名精确匹配。不得把已知冲突留给后续恢复，否则同一批次的其他收藏夹也可能被阻塞。

[#11](https://github.com/cliallo-shiki/PicaKeep/pull/11) 的冲突检查覆盖目标库的表、视图和索引。重命名涉及多个库时，写入恢复记录前要逐库检查。回归需同时确认原夹仍可用、下一次合法写入不受阻，见 08 号计划 §34。

- `groupId` 是**唯一标识**；默认组固定为 `localFavoriteDefaultGroupId`（`LocalFavoriteGroupView.defaultGroupId`，`local_favorite_group_service.dart:114`）。
- 默认组**稳定不可删**；删非空组时必须先把夹迁回默认组并保留内容。
- 夹→组的反查 `groupIdOfFolder` 在找不到时**回落 `defaultGroupId`**（`:105-109`），即"未知夹一律视为默认组"，不允许出现无组归属的夹。

## 3. folder：逻辑 vs 物理

- `LocalFavoriteFolderView` 是**逻辑夹**视图；`foldersOf(groupId)` 按 `groupId` 过滤后按索引序返回（`:90-100`）。
- 同名夹在主库/次库各有一份**物理 binding**：显示归属优先主库，仅当次库存在才用次库 binding。
- 对逻辑夹移动时**同步当前可见同名物理 binding**，模式往返不得随机换组；移动**不改变物理写入位置**。

## 4. canonical 与主库优先合并

- `_canonicalFavoriteTypeIdentity`（`local_favorites.dart:94`）是收藏类型的规范化去重键；`FavoriteEntryView` 的 `identity` 复用它（`:580-581`）。
- 合并口径：**canonical 去重 + 主库 primary 优先**（`isPrimary: index == 0`，`:687`）；当前可见同名夹沿既有主库优先合并。

## 5. 阶段机与恢复顺序

durable journal 先把"要做什么"落盘，再逐库提交（`local_favorite_group_service.dart:5-20` 的注释即契约）。**持久阶段枚举是 `LocalFavoriteGroupJournalPhase`（`local_favorite_group_models.dart:330`）**，值为：

```
prepared → legacyApplied → metadataCommitted → committed
```

- **prepare 前零 legacy 修改**；prepare 后**不再接受取消**，只做「完成」或「恢复」。
- **旧版遗留的名称冲突 prepared（≤ v1.16.0 的 bug）**：若创建/重命名在 `prepared` 阶段遗留，且目标名已被别的对象（SQLite `NOCASE` 规则）占用、且没有任何物理改名发生，恢复时放弃该 op（保留既有表/条目/绑定，不建表、不 bind 新名），只把 journal 推到 `committed` 并走正常终态清理以解除 `restricted`（`_abandonConflictingStructureOp`）。有部分物理改名的多库重命名仍按原冲突暴露。测试见 `test/local_favorite_group_recovery_test.dart` 的「旧版遗留」。
- 取消令牌**只在 durable prepare 之前**有效（`local_favorite_group_service.dart:183`）。
- 组库在**一个事务**里写 bindings/映射，并在**同一 tx 内**把阶段推进到 `committed`（`:1175-1178`）；每个物理库各用**一个事务**提交，**全部**成功后才推进到 `legacyApplied`。
- ⚠️ **`LocalFavoriteCommitWindow`（`:174-181`：`preparePersisted/physicalCommitted/legacyApplied/metadataCommitted/ownerSynced/terminalCleaned`）只是观测 hook 的枚举，由 `_hitCommitWindow` 打点，不是持久 phase**，不得与 `LocalFavoriteGroupJournalPhase` 混为一谈；`metadataCommitted` 与 `committed` 同 tx 的窗口里，导入的 committed 不得被当成 hook 枚举成员解释。

## 6. pending：先 settle，再拿根租约

- `settleQueue()`（`local_favorites.dart:749`）在根切换入口前把所有在飞/排队操作排空；队列是否有在飞操作决定「先 settle 还是直接拒绝」（`:643`）。
- 顺序固定：**冻结 → settleQueue → 拿根租约**；settle 到一半换句柄会让恢复现场与 prepare 时不一致（`:780` 注释明确禁止）。
- 切根失败时：`_finishRootSwitch`（`local_favorite_group_service.dart:1969-1986`）**回滚运行时指针并重开 manager**，必要时置 `restricted`；**已 durable 落盘的 `persistConfiguration` settings 不会自动回滚**——应用级跨库操作**不是**事务，不得表述为「失败整体回滚且不写」。
- 启动期：**先读旧根索引（index）再落到 ambient 根**；索引缺失只降级，不删证据。

## 7. unknown / conflict → restricted，不删证据

- 组库不可读/版本未知/索引冲突时，视图降级为 `restricted: true`（`:62`、`:76`、`:119`），并给出 `restrictionReason`。
- 受限状态下**保留索引条目与证据**，不做补表、不默认化、不删旧根；`canRepairLegacySchema=false` 时不得尝试修复。
- **未知 pending 不能当作空表**，也不能用空结果覆盖已有内容。

## 8. durable 导入交接（T → F2）

`user_data_transfer.dart:167-178` 定义导入侧的 durable import op 与 `onDurableOwnership` 回调：

- 该回调**仅在输入副本、索引与 journal 均已持久化后**触发；**通知前失败由 T 清理**，**通知后归 F2 属主**。
- 顺序（`local_favorite_group_service.dart:2474`、`:3144-3167`）：**`inputStore.prepare` 输入副本落盘 → `_recordPendingIndex` 索引 → `prepareJournal` → `onDurableOwnership`** → 各库 commit。
- **journal 必在输入副本之后**：durable input 尚未落盘时不得先写 journal，否则恢复会指向不存在的输入；**不得表述为「prepare 已先于 input」**。
- durable 导入输入仓库是**被动**的（只存取、不判断阶段、不做恢复，`local_favorite_groups_transfer.dart:937`）。
- post-commit 的 cleanup 失败只记为 warning，不得回滚已提交结果。
- receipt 语义：F2 收到通知即承担后续恢复责任，T 不得在通知后再清理输入。

## 9. 根身份与 caller override

- 三种模式：`currentOnly='0'`、`currentAndOriginal='1'`、`originalOnly='2'`，模式键为 `settings[75]`（`local_data_source.dart:5-8`）。
- `_managedDataRootOverride` 只由 resolver 路径写；空解析**不得**清 GUI 侧 override（M1 已修，见 `docs/计划/round-01/06-计划-统一缓存体验优化与收藏分组.md`）。
- **旧 caller 保持 override 语义**：读根时 override 优先于模式推导；根切换走租约，失败只回滚**运行时指针与 manager**（见 §6），已落盘的 settings 不回滚。

## 10. 结构写 await durable，不得早 200

**针对结构写（create / add / remove 等改动组库与 legacy 夹的操作）**：入口必须**等 durable 持久化完成**再返回成功；**不得在持久化前回 200**（否则客户端以为已落库，实际只在内存）。

⚠️ 这里的对象是**结构写**，不是「AI/REST 去做 package import」——AI 会话与 REST 走的是同一套结构写入口，因此同样受该 await 约束。C 专项已用 `+9/0` 验证一次（见 §证据窗口）。

## 11. reset 并发窗口与 slots 门禁

- reset 与根切换共享同一租约：**reset 在并发窗口内不得与在飞操作交错**，先 settle 再执行。
- `unknown` prompt slots 属门禁：未决时不得静默放行，也不得当作已确认。

## 12. 复制跨根排序（长期契约；**实现当前待 next4 独审与动态**）

- **必须**保持 `getAllComics` 的 `display_order → timeString` 逻辑顺序，而非仅物理顺序。
- `display_order` 必须**连续**（中间不空号），跨根合并后重排不得产生空洞。
- 复制在**后台**执行且有界，**单个物理事务**写入。
- ⚠️ 该实现正由 worker 作者写入、**未经 next4 独立审与动态验证**：本文只记长期契约，**不写已实现、不写已绿**。

## 13. U 组件（stable groupId / pager 保存 / 文件位置，门槛 44 / 2x）

分组顺序改变时，`FavoriteGroupPager` 按选中组 ID 确定初始页。新控制器配合新的 PageView 身份，且不从 PageStorage 恢复旧页码。顺序不变时仍复用控制器。`GroupTabBar` 在浏览和选目标两态均支持键盘激活。

- 组件层以 **stable `groupId`** 为键，不依赖列表下标；pager 保存的是 groupId 而非 index。
- 文件位置沿用上文的组库/legacy 库路径，不另建第三份真源。
- 验收门槛为既有 **44 / 2x** 口径。
- **选目标态（就地选目标：移动到/复制到分组）**：进入时把来源组固定在 `_pickOriginGroupId`；横滑/切组只是改变当前浏览组（`selectedGroupId`），不清选中、不清选目标态，底栏与呼吸照常保留；确认时的 origin 与「来源组不可作目标」都以固定来源组为准。系统返回先取消选目标回普通多选（保留选中），再返回才清多选；`TickerMode` 禁用（主 tab 保活切走/页面被盖住）时也取消选目标。见 08 §33。

**2026-11-14 落地后补充（收藏页结构契约）**：

- **整页一条滚动流，不分区**。收藏页（本地视图）把四段接在**同一个 `CustomScrollView`** 里，从上到下：网络源区 → 5 个操作按钮 → 分组 chip 行 → 当前组的夹网格。整页一个滚动条，**没有"再点一下才展开"的第二态**（`collapseDrawer` 对本地是 no-op）。
- **本地视图恒展开**由 `_drawerVisible` 判定（`_currentFolder == null && _selectedNetworkSource == null`）；进夹、选中网络源时收起，因为那两态的内容区是另一片独立内容，不透明的抽屉会把它整块盖住。
- **网络源区交互（130）**：本地抽屉只挂一棵 NetworkSourcesReorderList。收起态最多三行、禁滚禁拖；从默认行、网络标题、网络源三行或其留白**上滑**可展开，**外层 `CustomScrollView` 在 `minScrollExtent` 时下拉也能展开**（滚到中间时下拉仍归外层滚动，网络区不抢）。**跟手是 1:1**：行程 `_panelTravel` 由 `_NetworkSourcesSection` 在布局时回填 `full − collapsed`（手机竖屏约 374dp；不再是固定 164dp 的 2.3 倍放大），手指走多少 dp 边界就走多少 dp。展开阈值是 accept 之后的生效位移 40dp 换算成比例 `40 / _panelTravel`（真机 0.107、测试 366 行程 0.109；行程不足 40dp 的矮窗封顶 1.0），快甩 ≥700dp/s 也能展开；展开态操作行上滑收起仍按半程 0.5（= 183dp 生效）或甩速。`DragStartBehavior.start` 会先吃掉 8~18dp 设备阈值；`_PanelDrag` 用它（onStart 的 globalPosition 是 accept 位置、不补发 accept 前位移），跟手期间 `_panel` clamp 0..1；**松手收尾统一 320ms `Curves.easeOutBack`**（`_panel` bounds 放宽 ±6% 让过冲生效），点击 chevron / 悬浮按钮仍是 320ms `Curves.easeOutCubic`。操作行和本地夹不触发展开，收起时可从这些位置上滑翻页。展开态网络区内可滚动和长按排序，从操作行上滑、点收起或按系统返回可收起。桌面保留悬浮开关。面板与整页滚动共用设备手势阈值，轻触默认行不会回顶。拖动中可以反向拖回，松手后才同步会话。排序点按触发双波峰和居中提示。
- **网络源区展开/折叠的进源契约（81 号计划 §14，2026-12-19 修复）**：`_networkSourcesExpanded` 是页面 State 里网络区是否展开铺满的态。**进源时仍自动收起**（§4 P0 原设计：展开区会把下方操作区/分组 chip 行推掉，内容区与源页争同一段高度）；但进入前先由 `_openNetworkSource` 把用户那一刻的展开态记进 `_networkSourcesExpandedBeforeEnter`，**离开源回到主列表时恢复进入前那一态**（展开进 → 返回仍展开；折叠进 → 返回仍折叠）。所有退出路径都必须恢复：顶栏点击与系统返回都汇到 `_exitNetworkSource`（`NetworkFavoriteWidget.onExitSource` ← 内部 `PopScope` 回调）；源被停用/不再列出而由 `_handleSourceAvailability` 清掉 `_selectedNetworkSource` 时同样调用 `_restoreNetworkSourcesExpandedAfterLeavingSource`。手动点悬浮按钮 `_toggleNetworkSources` 与展开态点分组 chip `_selectGroup` 照常切换（用户操作优先）。展开态同样写进 `_FavoritesPageSession.networkSourcesExpanded`（与 `currentFolder`/`currentGroupId`/`foldersExpanded` 同一内存态，不落盘）：主 tab 保活时 State 不销毁，页面被重建时 `initState` 也能还原，`debugResetSession()` 一并重置。进源前若已经所在收集合层（`_openFolder`）不影响该态。滚动偏移不保证恢复（展开列表 `NetworkSourcesReorderList` 自持 `ScrollController`，收起卸载、返回重建后从顶部开始）。
- **夹网格不再自己滚**：`shrinkWrap: true` + `NeverScrollableScrollPhysics`。因此**换组不再按组记忆滚动偏移**（`PageStorageKey` 已删）；"回到组顶部"是新组内容变短的几何结果，不是记忆。
  ⚠️ 注意 `NeverScrollableScrollPhysics` **只禁手势**，`maxScrollExtent` 仍按内容算（可为非 0）——**不要**拿它断言 `== 0`；契约断言用 `shrinkWrap` + `physics` 类型 + `allowUserScrolling == false`。
- **pager 在 sliver 里需要显式高度**（原内容区靠 `Expanded` 撑满）。高度 = `tabStrip(42) + 多选栏(0 或实测) + 网格(8 + rows×tileHeight + (rows-1)×8 + 16)`；列数 `(maxWidth/340).ceil().clamp(1,4)` 必须与 pager 内部同一算式。
- **多选栏与空态高度按当帧实测**，不写死：2 倍字号下两者都会换行变高，写死会让网格被裁且（因不可滚）救不回来。
- **失败态面板要能滚**：`_buildBody()` 的 loadIssue 分支在矮槽（实测 88 dp）里放不下 ≈140 dp 内容，已包 `SingleChildScrollView` 兜底（与空态同一处理），**不裁切、不缩字号**。
- **测试隔离**：`_FavoritesPageSession`（`currentFolder` / `currentGroupId` / `foldersExpanded`）是**跨页面实例**的静态状态（生产中用于"切 tab 回来仍在原夹"），测试必须每例调 `MainFavoritesPage.debugResetSession()` 重置，否则用例顺序会变成隐性依赖。

**夹卡片与菜单入口（2026-11-14 第二批）**：

- **卡片回落历史样式**（`git show 1362e97` 的 `_FolderTile`）：行高基准 **48**（`minHeight`）、圆角 10、内边距 `horizontal: 12`、图标 `Icons.folder` 24 `secondary` 且**不随选中变化**、夹名 15px 单行省略、数量胶囊 `primaryContainer`/`onPrimaryContainer`/`minWidth: 28`/padding 8·3/12px、底色**恒透明**。
- **`heightFor` 不硬编码 48**：按 `文字高 + padding*2 + 2.4` 算并对齐到 4 的倍数，2 倍字号自然抬到 64。**`_verticalBorder = 2.4` 是给 `ComicSelectionFrame` 的 1.2/边描边预留**（该组件是 `Padding → Tween → DecoratedBox`，`DecoratedBox` 不参与布局，所以描边实际不吃高度；这个预留是双保险）。
- **⋮ 按钮已删除，长按是菜单入口**（⋮ 的 44dp 会把行高顶到 64，删掉才回得到 48）。菜单**首项为「多选」**，点它该夹直接进多选并已选中。
- **长按语义分两态**：普通态 → 弹菜单；**多选态 → 切换选中，不弹菜单**（多选态 `onMenu` 传 null ⇒ tile 不挂 `onLongPressStart`/`onSecondaryTapDown`，改挂 `InkWell.onLongPress`，两个 `LongPressGestureRecognizer` 任一时刻只存在一个，不竞争）。
- **数据流单向**：菜单只返回 `FolderMenuAction`，`FavoriteGroupPager` `await` 后自己决定（`multiSelect` → 自己 `_enterSelection`），页面侧 `multiSelect` 分支显式 `return`。**不要**用 `GlobalKey` 反向控制 pager 内部状态。
- **`busy` 时双失效**：`onLongPressStart` / `onSecondaryTapDown` / `onTap` 全部为 null ⇒ 既不弹菜单也不切选中，"后台 copy 未完成不能重复发起同夹操作"这条防护不依赖 ⋮ 存在。
- **`Semantics.hint` 必须按状态给，不能无条件挂**：`busy → null`（`enabled: false` 已表意）、`selecting → '点击切换选中'`（是单击不是双击）、无菜单宿主 → `null`（没入口可提示）、普通态有菜单 → `'长按管理此收藏夹'`。**这条 hint 是去掉 ⋮ 后唯一的可发现性通道，说反话比没有更糟。**

## 14. settings 真源（2026-11-12 更正）

**旧描述「settings 真源是 prefs」已过时。** 实际为：

`<App.dataPath>/settings` disk authority → prefs mirror → live publish；按**规范化 settings 路径**串行提交（`SettingsCommitCoordinator`），`132/137/180` 等项受标签协议保护。未知 pending 不得当空表、也不得随便覆盖。

---

## 15. 收藏操作界面（面板 / 对话框）与分组的关系

**当前仍是扁平、不感知分组**，属**已知缺口**，不是既有设计：

- `platform_favorite_panel.dart` 的本地页用 `folderNames` 平铺（约 L692）；建夹在 L457 且**不带 groupId**（L456 注释：「新建夹不带 groupId：进默认组（面板不是分组移动/复制入口）」）。`local_favorite_actions.dart` 同构。
- 数据层**其实支持**：`createFolder` 有可选 `groupId`；`moveFolders` / `copyFolder` **只存在于服务与 bridge 层，manager 没有**。
- 设计稿与 Dart 预览已就绪（`design/favorite-ops-light/` 13 屏、`build/favorite-ops-dart-preview/`），**尚未实施**；详见 `docs/调研/04-调研-收藏操作界面现状.md` 与 `交接待办.md` 第 68 项。


**网络收藏入口与多选下载（2026-11-27）**：`MainFavoritesPage` 的网络来源整行选择及 `_drawerVisible`/`PopScope` 返回折叠位于 `pages/favorites/main_favorites_page.dart`。进入来源后，`NetworkFavoritesPage` 让普通列表与 Pixiv 瀑布流共用页面级 `BatchDownloadSession`：长按/右键菜单选择或选中态点击立即登记，作品详情由 session 限并发后台准备；多章节作品只在用户点下载后按选择顺序复用 deferred 章节选择器，确认后调用原下载服务。准备失败项可留选重试，离页、切源、文件夹或账号变化会拒绝迟到结果。两类卡片均不覆盖圆形“···”，普通列表和 Pixiv 瀑布流保留桌面右键菜单；来源标题继续通过顶栏点击折回来源列表。网络收藏下拉刷新成功会推进封面 ready 展示周期，但不重播旧卡入场；分页、失败/错误重试、收藏/下载通知与滚回不推进。共享层契约及本轮待验证项见 `../计划/round-01/17-计划-多选下载.md` §14 与 `交接待办.md` 第 82 项，刷新周期见 16 号计划 §26。

**JS 收藏加入多选下载与已下载候选（2026-12-19，116 号）**：本地收藏夹内容页 `ComicsPageView` 的 `_prepareLocalBatchComic` 先调 `resolveJsFavoriteBatchTarget`（识别 `js:custom_js_<key>:<id>` 包装、裸 target + type 反查、以及落库归一后的裸 `'<jsKey>'.hashCode`；先经 `isBuiltinOrLegacyFavoriteType` 排除内置 type 与撞内置旧 hash，`ikmmh`/`baozi` 不排；跨源脏数据不猜），命中后复用 `prepareOnlineBatchDownloadPlan` 的 JS 分支（同一 `_chapterPlan` 延迟选章/已下载过滤/入队 `enqueueJsSource`），不再走 `_loadLocalFavoriteBatchDownloadPlan`（后者仍只服务内置 6 源）。`FavoriteItem.candidateDownloadIds()` 在 `_addJsFavoriteDownloadIds` 追加 `js_<sha256>`（不早于原 target 候选、`first` 不变），已下载徽标/本地优先打开因此能认 JS 下载记录。本地搜索批量下载（`_batchDownloadSelected`）在 `spec` 判定前同样前置该分流；「更新信息」的 `favoriteSourceKeyForType` 识别 JS 源（含裸 hash），`updateLocalFavoritesCardInfo` 先只读统一详情缓存（命中 → 0 次详情）、未命中经 `runtime.detail` 写回名称/作者/封面（`tags` 自 120 号起改为详情全量，见 §16；不依赖 `FavoriteData`；缺 `comic.loadInfo` 计 unsupported，运行时不可用计 failed）。真机未验，待办见 `交接待办.md` §五十二 146，细节见 116 §12。

**在线条目转存本地与在线搜索/网络收藏多选收藏（2026-12-19，118 号）**：在线条目（`BaseComic` + `ComicSource`）→ 本地收藏 `FavoriteItem` 的唯一构造位于 `pages/online_common/online_comic_favorite_item.dart`：内置 6 源按 `FavoriteType` 真枚举、`target = comic.id.trim()` 原样；JS 源（`custom_js_<key>`）写 `js:custom_js_<key>:<id>` + `FavoriteType('custom_js_<key>'.hashCode)`（原始 key 大小写，与 `js_comic_page.dart` 的 `_favoriteItem` 同源）；声明式（非 JS `custom_*`）/未知源返回可读原因不写库（不再回落到 picacg 0），空 id 拒绝；author 沿用列表字段 `resolveSourceAuthors(source, flatTags: comic.tags, fallbackAuthor: comic.subTitle)`（不拉详情）。`BatchDownloadActionBar` 可选 `onAddToLocalFavorite`（默认 null 不渲染；仅网络收藏 2 处 + 在线搜索 1 处传入）+ `addToLocalFavoriteLabel`，icon-only 位于「导出清单」按钮**左边**（2026-12-19 真机反馈后：已选计数 → [收藏到本地] → [导出清单] → 取消 → 下载；在线搜索无导出 → [收藏到本地] → 取消 → 下载）；两页按 `session.selections` 的 key 取页面快照 `_batchSelectedComics`（不反查 `_items`），经 `buildOnlineFavoriteItems` 去重与跳过汇总后弹与本地收藏「复制到收藏夹」**同一底部面板** `showLocalFolderCopySheet`（写入模式：`sourceFolder: null` + `comics` + `multiSelect: true` + `allowCreateFolder: true` + `verb: '添加'`），`outcome.allCompleted && sameSelection` 才退出选择态；部分失败保留选择态可重试，取消（点遮罩/返回键/下拖）不写库；结果汇总走 `buildLocalFolderCopySummary(outcome, verb: '添加')` 与 `showLocalFolderCopyFeedback`；单条「转存本地」`_copyToLocal` 改用同一构造（旧 `_favoriteTypeForSource` 已删）。**2026-12-19 真机反馈修复**：已下载页 `_addToLocalFavoriteFolder`（`download_page.dart`）与本地搜索页 `_addSelectedToLocalFavorites`（`local_search_page.dart`）两处旧 `showAddToLocalFavoriteFolders` 调用一并改用同一面板（保留各自 `selectionSnapshot` 校验 / `allCompleted` 才退出 / `items` 构造 / 失败提示）；`showAddToLocalFavoriteFolders` 函数保留；面板新增可选 `allowCreateFolder`（**默认 false**，既有复制 / 移动 / 更新信息零变化；4 处「收藏到本地」传 true）：列表末尾「新收藏夹名称 + 新建并选中」，名字先暂存并自动勾选（行尾「待新建」标签），提交时 `_ensurePendingFolders` 才 `createFolder`（取消 / 不勾选不建空夹；建夹失败：单选留面板 `_error` 可重试；多选记 `targetFailures`、关面板 + 保留选择态并提示，重试需重开面板重输夹名；已有同名夹切组选中不重复建）；只选模式禁开（断言）。`LocalFolderCopyOutcome` 新增 `addedRelations` / `alreadyPresentRelations` / `failedRelations` / `allCompleted`；`buildLocalFolderCopySummary` 新增默认「复制」的 `verb`；`localFolderCopyOutcomeStatus(outcome)` 是写入结果反馈状态的唯一判定（`showLocalFolderCopyFeedback` 与两页「有跳过」分支共用；全部已存在且有跳过也是 `existing` 而非 partial）。真机未验，见 `docs/计划/round-01/118-计划-转存本地与在线搜索收藏本地.md` §12 与 `交接待办.md` §五十三 147。

此前桌面代理回归记录：网络收藏多选、来源标题、Pixiv 瀑布流合跑 **21 项通过**；本地选框/滚动保持/Pixiv 反馈合跑 **21 项通过、2 项跳过、0 项失败**，本地即时选章 **1 项通过**；探索主页/结果页合跑 **57 项通过、1 项跳过、0 项失败，exit 0**。这些是此前阶段结果，不代表本次 `select()`、菜单及刷新周期改动已复验。本轮页面测试等待共享文件编译修复后重跑。本地收藏多选下载与“整理收藏”仍是独立模式；网络收藏来源标题仍可由鼠标或触屏点击收起。真机、真实来源及实际下载表现未验，见 17 号计划 §11/§14 与 `交接待办.md` 第 82 项。

**JS 自定义源（2026-12-11 接入，2026-12-11 同日复核修订，107 号计划）**：网络收藏页的源集合是 `ComicSource.sources.where((s) => s.favoriteData != null && s.isListed)`，只认 `FavoriteData` 契约、不判断来源类型。JS 源自此在生产端补齐该契约：`ComicSource.refreshJsSourceRegistrations()` 构造 `ComicSource.named` 时挂 `favoriteData: jsFavoriteDataFor(jsKey, displayName)`，页面本身**一行未改**。适配层在 `comic_source/js_source/favorite_data.dart`；源能力结构持久化在 `JsSourceRecord.favorites`（三态：null 老索引未知 / `canList == false` 明确没有 / 真实结构），安装期探针只读 `typeof`（函数本体进索引会让 `saveJson` 抛错、整个源装不上），老索引用 `parseFavoritesDeclarationFromSource` 从 `.js` 文本静态补。`loadNext` 的续页游标是源的不透明值，以 Dart 值按 folder 存在 `JsFavoriteCursorQueue`（文件级、按 jsKey 常驻），第 N 页取第 N-1 页返回的 next；JS 值**不能**跨 eval 原样回传（`_jsToDart` 按值转 Map），所以不走句柄路线。多夹源的「全部」folder id：ehentai `-1` / jm `0` 写死在源文本里，收录在静态表 `jsKnownAllFavoritesFolderIds`（首屏初值，`loadFolders()` 读到的真实值优先）；komiic / wnacg 没有静态常量，`allFavoritesId` 为 **null**（venera 语义 = 该源没有「全部」这一档），网络收藏页因此不插假「全部」、首屏停在收藏夹列表，`loadComic` 在「全部」这一级也不再拿空串请求（2026-12-12 修复；此前空串兜底会让页面插一条点开必然 404 的假「全部」，见 107 号计划 §10）。多夹源的 `addOrDelFavorite` 不猜夹、不调 JS，直接返回与内置 komiic 一字不差的「请在详情页选择收藏夹」提示（`NetworkFavoriteAction` 本就没有 folder 位，属既有设计而非退化）。`loadNext` 已知到底（上一页 `next: null`）后不再发请求——ehentai 的 `next ?? url` 会回落到第 1 页，不拦会反复重拉。边界与依据见 `../计划/round-01/107-计划-JS源网络收藏接入.md` §7。**wnacg 收藏夹「暂无收藏夹」（2026-12-15，107 §11）**：根因不是收藏适配，而是登录在 `www.wnacg.com`、源 `baseUrl` 默认请求裸域 `wnacg.com`，host-only Cookie 在裸域请求上丢失；修复在 Cookie 落盘层（wnacg 官方域写父域 `.wnacg.com` 并清旧 host-only 副本，见 `../架构/settings.md` 兜底网页登录与粘贴行），收藏页零改动。点进具体收藏夹仍可能受源 1.0.6 `loadComics` URL 模板过时（`-page-{page}-` 与双 `.html.html`）影响；宿主不做 URL 兼容，等源作者更新。

**JS 源网络层逐跳重定向与收藏夹诊断（2026-12-15，107 §12）**：`comic_source/js_source/host/host_network.dart` 是全部 JS 源 HTTP 请求的唯一出口（`fetch` / `get` / `post` / `put` / `delete` / `patch` / `sendRequest` / `fetchBytes`）。`_clientFor` 必须保持 `followRedirects: false`，由 `_send` 逐跳重新 `client.request` 跟随 301/302/303/307/308：每跳重走 Dio 拦截器链，`CookieManager.onRequest` 按新 URI 重读 jar、`onResponse` 保存该跳 `Set-Cookie`；跨域去掉源里手写的 `cookie` / `cookie2` / `authorization` / `www-authenticate` / `host`；303 非 GET/HEAD 转 GET、301/302 仅 POST 转 GET、307/308 保留方法与体（RFC 7231 / 浏览器语义；与 Dart `isRedirect` 的差异见 107 §12.4）；5 跳上限、循环检测与相对 `Location` 解析对齐 Dart 默认；缺 / 非法 `Location` 不猜目标、3xx 原样交源。**为什么不能交回 Dart 自动跟随**：wnacg 登录在 `www.wnacg.com`、源默认请求裸域 `https://wnacg.com`，站点 302 到 `www`；Dio 拦截器不对重定向后的请求重跑，Dart `shouldCopyHeaderOnRedirect`（`http_impl.dart:3070-3086`；调用点 L3107 实参顺序与形参名相反）在「裸域 → www」方向不复制 `cookie` → 父域 Cookie 在 www 跳丢失 → 返回登录页 / 无 `<option>` → `loadFolders` 空表 →「暂无收藏夹」（§11 的父域 Cookie 仍是第一跳前提，两轮配合才完整）。诊断：`JS网络` 记每请求 `cookie=<条数>`、重定向跳 `302 <from> -> <to>`、最终 `status/bytes/redirects/options`；`favorite_data.dart` 的 `loadFolders` 返回 0 个夹 → `JS源` WARNING、非 0 → INFO（`favorites.loadFolders 返回 N 个收藏夹`）；日志只打条数 / 域名 / 类别，不打 Cookie 值与响应正文。2026-12-15 wnacg 真机验证通过：收藏夹列表可列出、可进入「萝莉」夹看到条目与封面（107 §12.6；父域 Cookie 见 §11.5）；重启后、退出登录后、其它收藏夹与翻页、其它 JS 源未逐项验证，详见 `../计划/round-01/107-计划-JS源网络收藏接入.md` §11.5/§12.6。

**入口可见性的登录前提（2026-12-12）**：`favoriteData != null` 之前还有一道 `ComicSource.jsSourceCanLogin` 判定——`jsFavoriteDataFor` 首行即 `if (!jsSourceCanLogin(jsKey)) return null;`，没有登录能力的 JS 源不会挂 `FavoriteData`，网络收藏入口随之消失（页面筛选一行未改，全仓 4 处 `favoriteData != null` 判断自动生效）。判据不能用 `JsAccountCapability.supportsLogin`：它只算账密 + 网页，**漏了 Cookie 登录**，只声明 `loginWithCookies` 的源（venera 源 API 允许这种形态）会被误判成「不能登录」；正确判据是 `canLoginAnything`（账密 / 网页 / Cookie 三要素并集，`webviewUrl` 需挡空串——只判 null 会把「声明了网页登录但没写 url」当成可用）。索引里没有账号元信息（老索引）或 `observed == false`（`unknown()` / `maybe()`）时退回安装期 `account` 能力位**乐观**判（误杀真能登录的老源比多显示一个入口更糟；`account` 能力位与账号元信息是同一次探测写下的）。判据与登录入口判据（`sourceHasLoginEntry`）同源，唯一分歧在「未知」的默认值：那边一律给入口，这边按能力位判，不要各写第三套判据。限制与依据：详情页收藏面板的「平台」页签仍只看 `hasAddOrDelFavorite`（收藏动作而非入口，未收口）；探针集 37 个完整源里活跃声明 `favorites` 的 17 个全部另有 `account` 与账密/网页登录声明，故本判定对已装源零行为变化（详见 `../计划/round-01/107-计划-JS源网络收藏接入.md` §9）。

## 16. 收藏到本地免等待 + 后台补全详情 tags + 一次详情全信息复用（2026-12-19 初版；2026-12-20 120 §13 改造；2026-12-21 122 统一详情获取能力升级）

- **统一详情获取能力（122 号，2026-12-21，当前现状）**：`foundation/online_comic_detail.dart`（纯数据类型，不 import `online_detail_info.dart`）定义 `OnlineComicChapter`、`OnlineComicDetail`（完整详情：章节/简介/页数/评分/时间/sourceExtras/thumbnails 等；`tags` 一律 `flattenDetailTags` 口径 + 原桶 `tagCategories`；`sourceExtras` 只放标量，Pixiv 的 authorId/illustType/isUgoira/viewCount/width/height；`thumbnails` 仅 JS）、`OnlineComicDetailFailureKind`、`OnlineComicDetailFetchResult`、`OnlineComicDetailFetcher`。`foundation/online_detail_info.dart` 的 `fetchOnlineComicDetail`：`invalidTarget` / `unsupportedSource` / `unsupportedDetail` / `failed` 分类；完整缓存命中（`fromCache:true`）→ 单飞 → 注入 `detailFetcher` 或默认分派（15s 超时）；`useCache:false` 跳过读缓存 + 单飞；`includeRawDetail:true` 跳过读缓存并绕过单飞、raw 仅本次返回不入缓存；成功 `writeCache && tags.isNotEmpty` 写完整缓存；返回 / 缓存的 detail.sourceKey 与 target 按入口 canonical 归一（内置 sourceKey 小写 / JS 保留 jsKey 大小写）。缓存同一张表（TTL 5min / LRU 128）条目为 `{info, detail, complete, storedAt}`：`putOnlineComicDetail` / `fetchOnlineComicDetail` 写 complete；`putOnlineDetailInfo` 写 partial（**有效 complete 不被覆盖**；过期 complete 视作不存在）；`peekOnlineComicDetail(requireComplete:true)` 不命中 partial 且不动 LRU（`requireComplete:false` 可读 partial 的 Info 字段）；`entry.info` 始终保存原 `OnlineDetailInfo` 实例（120 的 19 处 `identical` 仍成立）。单飞拆 `_onlineComicDetailInFlight` 与 `_legacyInfoInFlight`（`fetchOnlineDetailInfo` 的 `infoFetcher` legacy 路径）；`clearOnlineDetailInfoCache` 清两表。7 个完整映射 `onlineComicDetailFromXxx`（字段依据 AI `_xxxJson`，章节映射：picacg eps / jm series+epNames / komiic chapters(displayName,isBook) / js chapters+chapterGroups(group)）；7 个旧 `onlineDetailInfoFromXxx` 保留签名为投影（`toOnlineDetailInfo()` 是 `online_detail_info.dart` 里的 extension，保持模型文件单向依赖）；`fetchOnlineDetailInfo` / `peekOnlineDetailInfo` / `putOnlineDetailInfo` 签名与 120 语义不变（命中返回 `entry.info` 原实例；`infoFetcher != null` 走 legacy 路径）。`batch_download_entry_resolver` 的 `_cachePreparedOnlineDetail` 改为 `onlineComicDetailFromXxx` + `putOnlineComicDetail`（取数 switch / enqueue 不变，下载准备写的是完整详情缓存）；`local_favorites_update` 不改（内置 `fetchOnlineDetailInfo`、JS `peekOnlineDetailInfo` 现在能命中 complete、未命中写 partial）。完整说明与偏差见 122 §12；新增 `test/online_comic_detail_test.dart` 53 条。
- **统一详情全信息入口（`foundation/online_detail_info.dart`）**：`OnlineDetailInfo`（sourceKey/target/title/author/coverPath/tags/uploader/subTitle/fetchedAt）+ `OnlineDetailInfoFetcher`（测试注入；生产 null → 默认分派内置 6 源 + JS）；`onlineDetailCanonicalTarget`：内置 6 源 `resolveDetailTargetId`（jm/nhentai/pixiv 提取数字、EH 校验完整画廊链接、picacg/komiic 原样）、JS `JsComicIdentity(sourceKey.trim(), comicIdOfTarget(target)).target` 统一 `js:custom_js_<key>:<id>`（保留 jsKey 大小写；**残缺包装显式拒绝→null**，不拼双包装）、其它原样 trim；`onlineDetailCacheKey` = `sourceKey.trim().toLowerCase()+'|'+canonical`（canonical null → null）。缓存：进程内 `LinkedHashMap`，TTL 5min（`>= 5min` 过期懒淘汰）、容量 128 LRU（命中移新近、写入前删同 key 再插尾、超容量淘汰头部）；`putOnlineDetailInfo` 只接受内置 6 源或 JS 源、拒空 tags/不可规范化 target、不抛（`now` 仅测试）；`fetchOnlineDetailInfo`：canonical null → 不发请求返回 null；`useCache:true` 先读缓存 → 同 key single-flight（完成后清理）→ `infoFetcher ?? 默认分派` 整体 15s 超时（异常/超时/未知源/`Res.error` → null、`Log.warning('OnlineDetailInfo', ...)`、不抛）；**成功但 `tags` 空 → 照常返回 DTO、不入缓存**；`useCache:false` 跳过读缓存/单飞、成功仍写缓存；`peekOnlineDetailInfo` 只读缓存（同 key 规范化 + TTL/LRU 判定：命中返回 DTO、过期/未命中 null；不取数/不写缓存/不触发单飞；`now` 仅测试，120 §13 G4-S1 起 JS「更新信息」先查它）；`clearOnlineDetailInfoCache`/`onlineDetailInfoCacheSize` 仅测试。7 个逐源映射 `onlineDetailInfoFromPicacg/Jm/Eh/Nhentai/Komiic/Pixiv/Js`：author 口径逐字沿用原 `loadComicInfo`（JM `authors.join(', ').trim()`、NH `resolveNhentaiAuthors(info.tags)`、EH `resolveEhAuthorsFromFlatTags(info.toBrief().tags)`（用带 namespace 形态识别 artist，**tags 用 `Gallery.tags` 裸值**）、Picacg `info.author`、Komiic `authors.join(', ').trim()`、Pixiv `info.author`（不 trim）、JS `(info.uploader ?? info.subTitle).trim()`；空→null）；title/coverPath 空白→null 非空原样；tags 一律 `flattenDetailTags`（EH 裸值、NH 全桶、其它原样，**不是下载口径**）；EH 映射带 uploader（仅记录）；EH/NH 映射 `subTitle`（空白→null），JS `subTitle` 空白→null（122 §12.7）。
- **`online_detail_tags.dart` 对接（tags-only 兼容 API）**：`flattenDetailTags`/`resolveDetailTargetId`/`_stripEhNamespace` 定义移到 `online_detail_info.dart`，本文件 import + `export ... show`（原调用方 import 不变；**不保留两份定义**；本文件不 import `online_detail_info.dart` 的反向依赖）；`fetchOnlineDetailTags`：`fetcher != null` 直通保留（不读/写缓存、15s 超时、异常吞 null），默认路径 `final info = await fetchOnlineDetailInfo(...); return info?.tags;`（空 tags 成功→`[]`，null 才失败）；`fetchOnlineDetailTagsDefaultDispatch(builtInNetworkFetcher:)` 原实现保留；`enrichOnlineFavoriteItemsWithDetailTags` 保留（页面已不调用）；`OperationFeedbackTicket.update` 公共 API 保留（无业务调用方）。
- **「收藏到本地」三处免等待**（网络收藏多选 / 单条转存 / 在线搜索多选）：点击时同步取选择快照 + `buildOnlineFavoriteItems`/`buildOnlineFavoriteItem`（列表 tags 的 items；同步纯构造契约不变）→ **立即** `showLocalFolderCopySheet` / 单条 `showDialog`（无任何等待/进度提示）→ 写库返回（`outcome != null` / `addComic` 返回 `added|alreadyPresent`）后、**在 `if (!mounted) return;` / `if (!parentCtx.mounted) return;` 之前** `unawaited(backfillLocalFavoriteDetailTags(...))`（`sourceAtSubmit.key` 点击时快照；`added` 与 `alreadyPresent` 都补，`failed` 不补）。120 初版的 `_enrichingLocalFavoriteTags`/`_enrichTagsProgressTicket`/`_enrichLocalFavoriteTags`/`_show·_hideEnrichTagsProgress`、4 处拦截、await 后复核、二次 `isSubmitting` 守卫与 dispose 清理已删除；保留 `_batchDownloadSession.isSubmitting` 入口检查、`_isSameBatchSelection`、`allCompleted && sameSelection` 退出选择态、`skippedReasons` 与结果提示。
- **后台静默补全（`foundation/online_detail_backfill.dart`）**：`backfillLocalFavoriteDetailTags(sourceKey:, relations:, fetcher?, infoFetcher?)`——无 `BuildContext`/`State`/`mounted` 依赖、永不抛、不弹任何进度/失败提示；入口 `relations.toList(growable:false)`；只取 `added`+`alreadyPresent`（`failed`/`targetFailures` 不补；不扫描旧数据）；按 `(folder,target.trim(),typeKey)` 去重、按 target 分组（串行、同 target 只取一次详情；`fetcher` 直通 / 否则 `fetchOnlineDetailInfo`）；tags 空/失败→`skippedNoDetail` 不写、不重试；tags 非空→名下全部关系（跨夹/跨 type）各生成 `LocalFavoriteTagUpdate(folder,target,typeKey,tags)`，**一次** `LocalFavoritesManager().backfillComicTags(updates)`；`LocalFavoriteDetailTagBackfillReport` 记 `totalRelations/targets/fetched/skippedNoDetail/written/unchanged/failed` 并 `LogManager` 记录。`LocalFavoriteGroupService.backfillComicTagsAsync`：一次 `_runStructural`（一个队列项；`_requireReadyForWrite`）内逐条 `updateComicInfoWithoutNotification(..., tags:)` 只写 tags、按 `(folder,target,type)` 定位；空 tags 计 unchanged；返回 false（无变化/记录不存在/folder 不存在→`_dbForFolderWrite` 回退 primary 后 `_folderTableNameInDb==null`→false，不抛）计 unchanged（**不是失败**）；每条 try/catch 异常计 failed 继续；**仅 changed>0** 一次 `_emitAndSync`（一次快照 + 一次 folders 通知 + 一次封面属主同步）；空 updates 直接全 0 不排队。`LocalFavoriteTagUpdate`/`LocalFavoriteTagUpdateReport` 在 `local_favorites.dart`；`LocalFavoritesManager.backfillComicTags` 在 `local_favorites_comics.dart` extension。
- **下载准备写缓存（`batch_download_entry_resolver.dart`）**：内置 6 源 + JS 成功拿 detail 且 `_chapterPlan`/`_singleWorkPlan` 成功返回之后（`isCurrent` 早退/错误/detail 校验之后）`_cachePreparedOnlineDetail(() => onlineComicDetailFromXxx(detail, target: comic.id))` → `putOnlineComicDetail`（122 起写**完整详情**缓存；七处均显式 `target: comic.id`，JS：`onlineComicDetailFromJs(detail, sourceKey: source.key, target: comic.id)`；不用详情返回的 `detail.id`/`detail.link`——120 §13 G4-S2 修复后缓存 key 与收藏/更新点击 target 同口径）；try/catch 只记日志吞掉；不改下载行为/入参/错误路径/声明式分支；不改 `BatchDownloadSession`/`BatchDownloadPlan`。残余并发窗口（P1）：勾选后立刻收藏（prepare 在飞尚未 put）→ 后台补全与 prepare 各 1 次（未共享 in-flight）。
- **「更新信息」1 次请求（方案 B，`local_favorites_update.dart`）**：内置生产路径（`onlineDetailTagsFetcher == null`）改 `fetchOnlineDetailInfo` 一次拿全 DTO → name/author/coverPath/tags 全来自该详情（tags 仍经 `sanitizeFavoriteTags`；空→null 保留原值）；失败统一「作品详情获取失败」；空 tags 的 DTO 仍写其它字段且不 failed；全空→unsupported；仅 tags 非空→updated（旧 S5 边界在新路径消失）；`updateComicInfo` 返回 false 仍计 failed + 「本地记录未找到」（既有语义不改）；`loadComicInfo` 只用于判支持、不再调用（不改 6 个 built_in 实现）；`onlineDetailTagsFetcher != null` 的旧 `loadComicInfo + fetchOnlineDetailTags` 逻辑保留为**测试兼容分支**（生产永不传）；新增可选 `onlineDetailInfoFetcher`（测试注入）；不新增 `now` 参数。JS 分支先 `peekOnlineDetailInfo` 只读统一缓存（不取数/不单飞）：命中 → 用 DTO 按旧 JS 口径回写（`name=title`、`author=(uploader ?? subTitle).trim()`、`tags` 经 `sanitizeFavoriteTags` 空→null 保留原值、`coverPath`），**0 次 acquire / `runtime.detail`**；未命中 → 原路径 1 次 `runtime.detail`，成功后 `putOnlineDetailInfo(onlineDetailInfoFromJs(detail, sourceKey: sourceKey, target: comic.target))`（异常只记日志）；随后收藏补全 / 再次更新 TTL 内命中 0 次（120 §13 G4-S1）。
- **JS 本地详情「上传者」**（120 初版，保留）：`CustomDownloadedItem.uploader`（默认 `''`；旧 JSON 缺键读 `''`）、JS 下载记录 `_chapterItem` 写 `task.jsDetail.uploader ?? ''`、队列 JSON（`_jsDetailToQueueJson/FromQueueJson`）带 uploader、已下载列表回读包装 `OnlineDownloadedCustom` 也转发 uploader（G4 S7 修复）；`LocalComicDetailPage` 仅 `concrete is CustomDownloadedItem && isJsSourceKey(sourceKey)`（或 EH）显示「上传者」行，空串由 `add()` 过滤（旧记录不显示空行）。Pixiv/声明式/Komiic 等 `CustomDownloadedItem` 不显示。
- 验证与边界见 120 §13.14 回写；自动化全绿；**真机 2026-12-20 17:59 用户确认测试正常 → 120 已完成**（wnacg 2 项收藏后台补全 totalRelations=2 / targets=2 / fetched=2 / written=2、failed=0，日志 `picakeep-log-20261220_175739.txt`，详见 120 §13.14.8；未覆盖六源真实接口/限速/登录态）。待办见 `交接待办.md` 149/151/152（S6/S1/N11/N12 与 `updateComicInfo` no-op 语义、P1/P2 仍留）；残余风险：TTL 5 分钟内「更新信息」/补全可能写回旧详情（R1）；缓存为进程内全局，测试需 `setUp(clearOnlineDetailInfoCache)`（R2）；勾选准备与收藏后台补全并发窗口各 1 次（R3）；六源下载准备写缓存无端到端自动化（R5，T0 映射单测 + JS 端到端 T5 + 代码审查 + 真机）；标签含英文逗号 `join(',')→split(',')` 拆分（既有）；全量 tags 稀释本地搜索（用户已接受）；后台补全失败/空静默（下次「更新信息」可重试）；`updateComicInfo` no-op 计 failed（既有）；S6 部分成功提示、S1/N11 取消协议/版本判别、N12 禁用视觉仍待办（120 §13 G4 复审 S1/S2 已修复并回归：JS 更新复用统一缓存、下载准备写缓存 target 取点击 `comic.id`，详见 120 §13.14.7）。

- **venera 导入匹配的写回（89 §14 T6–T8，2026-12-21）**：独立匹配库 `${App.dataPath}/venera_match.db`（`venera_match_entries`，PK `(root_path, entry_id)`，`entry_id=download.id`；`covered/uncovered/matched/ignored`）。匹配成功写两处：① `download` 行 json 白名单（`sourceKey/comicId/sourceName/cover/tags/uploader/subTitle/pageCount`；**不写** `name`/`title`/`directory` 等）；② 收藏夹 4 字段（`updateComicInfo` 的 name/author/tags/coverPath，仅有 `favorite_*` 线索时）。EH 的 `comicId` 写完整链接（`detail.target`）。重导回放用 `matched_source_key` + `matched_comic_id` + `matched_meta_json`；staging 重建是逐条 upsert（不删旧行）→ 对账按当前目录实际存在为准。详情从 122 `fetchOnlineComicDetail` 取。见 89 §14。
- **「更新信息」成功 → 匹配队列同步已匹配（124 §124.16，2026-12-26）**：`updateLocalFavoritesCardInfo` 每条 `updated` / `unchanged` 成功后调 `syncVeneraMatchAfterFavoriteInfoUpdate`（读更新后的收藏条目构造 `VeneraMatchMeta`；`matchedSourceKey`=实际详情源、`matchedTarget`=canonical、`matchedComicId`=收藏 target）→ `VeneraFavoriteUpdateMatchSync.syncAfterFavoriteUpdate`（`readVeneraStagingRoot()` 空根跳过、异常吞掉返回 0）→ `VeneraMatchStore.markMatchedByFavoriteIdentity`（124 §124.18 起逐级放宽查找：先 `favorite_folder`+`favorite_target`+`favorite_type` 全等 → 忽略 folder（target+type）→ 仅 target；`state IN ('covered','uncovered')`；多行全标；已 matched / ignored 不动；不计 `attempt_count`；清 `last_error_*`；兼容命中/未命中记日志）。另 124 §124.19：覆盖档详情失败兜底反搜**只用对应源**（detailSourceKey），未覆盖档仍是内置 4 源。`VeneraMatchVia` 新值 `favoriteUpdate`（管理页已匹配行副标题「更新信息同步」；旧值只增不改）。**只改匹配队列、不写 download 行**——回放快照齐全，打开匹配页 warm-up `syncFromStaging(replay:true)` 或下次对账补写 download 行；重导基线变化时 `favoriteUpdate` 与 auto/covered 同口径（仍指同一作品才保留）。`main_favorites_page._runAutoUpdateAndRefresh` 成功分支再调一次（幂等，覆盖注入 runner）；手动更新（`LocalFavoriteUpdateDialog`）同一函数链路已覆盖。见 124 §124.16 / §124.17。
- **更新信息成功写自动更新成功记录（124 §124.21，2026-12-26）**：`updateLocalFavoritesCardInfo` 每条 `updated` / `unchanged` 成功（JS 源 / 内置生产 / `onlineDetailTagsFetcher` 旧兼容分支）都会调 `markLocalFavoriteAutoUpdateSucceeded`（`foundation/local_favorites_auto_update.dart`）——key 同自动队列（`localFavoriteAutoUpdateRecordKey` = `'$folder|<type.key>|<target>'`）、value = `LocalFavoriteAutoUpdateRecord(succeeded: true, lastAttemptAt: now)`（JSON `at` / `ok`）；合并读改写整表、只改这一条，异常只记日志、不影响更新结果。动机：成功记录原本只在自动队列 `_drain` 写，手动「更新信息」/ 导入后更新阶段成功不写 → 滚动时自动队列把刚更新完的条目当「从未更新过」重新入队再拉详情（用户 12-26 17:37 真机卡顿）。队列缓存同步：`saveLocalFavoriteAutoUpdateRecords` 写成功后自增进程内修订号 `localFavoriteAutoUpdateRecordsRevision`，`LocalFavoritesAutoUpdateQueue._loadRecords` 发现缓存修订号不一致即重读 prefs（入队判定 / `_drain` 写记录前）→ 同会话手动更新成功后自动队列不再重复入队。`localFavoriteNeedsAutoUpdate` 判据未改（有成功记录 → 不需要；失败冷却中 → 不需要；其余 → 需要）；读改写未加跨写者锁。测试见 `local_favorites_auto_update_test`、`local_favorites_update_unchanged_test`、`local_favorites_update_js_test`（124 §124.21）。
- **AI 接入统一详情（123 号 P0，2026-12-21）不改收藏写回逻辑**：仅 AI 工具取数改走 `fetchOnlineComicDetail`（适配层 `ai_comic_detail_json.dart` 还原旧 JSON），见 123 计划。

## 17. 收藏展示顺序与多选（2026-12-27）

主收藏页与独立收藏夹每次构建使用同一份排序结果生成当前网格和详情的翻页列表。独立夹只在生成子项前计算一次展示顺序，避免逐项重新排序。展示排序不改数据库中的原序。

独立夹的选择集使用 `FavoriteItem` 的类型和目标判断相等。删除时快照已选条目，不再按最新展示位置反查。切换排序仍退出多选。回归见 `test/local_favorites_selection_frame_test.dart`，方案见 124 §124.27。

[#7](https://github.com/cliallo-shiki/PicaKeep/pull/7) 已记录收藏夹手动测试。下载状态改变导致重排时，组件测试已覆盖选中框和删除目标。仍需在设备上测量大收藏夹的帧耗时，复核重排后的删除行为，见 124 号计划 §124.28。

## 证据窗口

- **U 落回（2026-11-14）**：`local_favorites_scroll_retention_test` **`+10 ~2 -0` 全绿**、`local_favorite_groups_ui_test` **`+19 -4`**（红名与 119 基线零差异）、`favorites_action_row_layout_test` + `network_favorites_back_collapse_test` **`+13` 全绿**、old8 **`+41 -1`**、52px `RenderFlex` 溢出 **0 次**、`analyze` 四文件各 0 issue；`flutter build apk --debug` / `--profile` 均成功。日志 `build/06-validation/168*`、`171*`、`172*`。
- Core `B84`：round-next3 两 suite **45 pass / 0 fail**、analyze 0 error、closure 12 文件 drift 0（对应 service `11BD0DB0…`、favorites `9E0820BF…`）。
- T `B91`：新 fixture 两 suite **113 pass / 0 fail**（udt 72 + groups 41）、closure 15 文件 drift 0（UDT `260C249A…`）。
- C `B93`：AI/REST test **9 pass / 0 fail**、analyze 0 error、closure 14 文件 drift 0。
- ⚠️ 上述 B84/B91/B93 三组仅覆盖**旧 worker `D9D7` 版**窗口；**不能据此说 next4 已验**。

## 未核 / 不在本文范围

- 复制跨根 order/time 排序的**当前实现**（worker 写入中，待 next4 独审 + 动态）。
- **收藏操作界面**（面板 / 对话框）的分组化改造未实施，见第 15 节。
- 收藏页**样式统一与组件抽取**未做：探索页的来源 `TabBar` 与收藏页 chip 条目前仍是两套实现（探索页用 `TabController.index`、收藏页用稳定 `groupId`），下一轮才会抽受控 `SourceTabBar`。
- 真机端到端三处未验（下载后点条目是否转本地详情、长按菜单「阅读」「查看详情」是否与点击一致、无法打开条目能否看到提示）。
- F3/F4 未跑；真实源、设备、profile 均未验。

### 搜索定位（129）

LocalSearchPage 与 DownloadPage 的搜索多选共用 SearchLocationLauncher。同一搜索保留一个按稳定 ID 排列的会话；目标页的定位序号和高亮与操作队列分开。目标页多选隐藏会话导航，回到搜索页保留勾选。
