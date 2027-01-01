# 架构 · AI 页面与手机导航壳

> 现状快照（2026-12-14，111 号计划执行后）。只写读代码看不出来的契约、禁区与已知坑；过程见 `docs/计划/round-01/111-计划-AI界面正式接入.md`。
> 覆盖面：`lib/pages/ai/ai_page.dart`、`lib/pages/ai/ai_chat_page.dart`、`lib/components/ai_main_nav_bridge.dart`、`lib/components/navigation_bar.dart` 的 AI 相关分支、`lib/pages/main_page.dart` 的桥接线。
> 视觉真源：改版范围内的样式/动画/手势参数一律以 `test/ui_preview/ai_chat/preview.dart` 为准；`lib/` 禁止 import `test/ui_preview/**`。

## 何时读我

- 要动 AI 页面渲染（消息/工具行/侧栏/顶栏/浮动标题/输入区）→ 先读本文「区域归属」与「手势优先级」。
- 要动手机底栏、顶栏、Tab 切换 → 先读「导航桥契约」。
- 出现「AI 页滑不动 / 返回键被吞 / 底栏不出来 / 小 Tab 图标异常」→ 看「已知坑」。

## 分层结构

```
MainPage (__MainPageState)
 ├─ 创建并 StateController.put(AiMainNavBridge)  ← 唯一导航真源出口
 ├─ _tabs（Tab 唯一来源，含 MainTabId.ai）
 └─ NaviPane（顶栏/底栏/内容预留/手势）
      └─ pageBuilder → AiPage（无状态壳，直接 return const AiChatPage()）
           └─ AiChatPage（Scaffold + AppBar + 消息区 + 输入区 + 自绘侧栏）
                └─ StateController.findOrNull<AiMainNavBridge>()  ← 只读消费
```

- `AiPage` **保持无状态壳**，不承载传参链路；A 组（`ai_chat_page.dart`）不 import `main_page.dart`/`navigation_bar.dart` 内部。
- `AiMainNavBridge` 是 A 组与导航壳之间**唯一**通道；绕过它直接读 `MainPage` 私有成员在 Dart 库级私有下本就不可能，也不允许新开耦合。

## 导航桥契约（`lib/components/ai_main_nav_bridge.dart`）

`AiMainNavBridge extends StateController`，`StateController.findOrNull<T>()` 按 `is` 匹配抽象类型可命中私有实现。

| 成员 | 语义 |
|---|---|
| `activeIndex` / `tabs` / `isAiActive` | **闭包实时读** `_activeTab.value` / `_tabs`，不是快照——切 Tab 时 `MainPage` 不 rebuild，快照必过期 |
| `selectTab(int)` / `selectRelativeTab(int)` | 内部走正式 `_selectMainTab`（含导航锁、Haptic、clamp）；越界**不循环**，直接忽略 |
| `onOnlineSearch` / `onSearch` / `onSettings` | 由 `MainPage` 包装 `_openHubPage` 注入（保留导航锁与 350ms 防连点）；`components/` 是低层库，不得反向 import `pages/` |
| `begin/update/endBottomBarDrag` | 位移为逻辑像素、向上为负；未 begin 先 update、重复 end 均为安全 no-op |

- 归属：`MainPage.initState` 创建并 put，`dispose` 先注销桥再释放 `_activeTab`；`NaviPane` 只 `findOrNull` 读 `isAiActive`，不持有、不写回。
- AI 页判定：`_tabs.indexWhere((t) => t.id == MainTabId.ai)` + `_activeTab.value` 比较，**禁止硬编码下标**（服务信息 Tab 开关会让下标漂移）。
- 消费方必须降级：取不到桥时（独立预览/测试宿主）不渲染小 Tab、不启用横滑换页、不拦手势。

## 区域归属（谁改哪个文件）

| 区域 | 渲染/实现归属 | 关键点 |
|---|---|---|
| 消息渲染、工具/思考提示行、会话侧栏、浮动标题、输入区外壳与横滑、AI 页 AppBar 内容 | `lib/pages/ai/ai_chat_page.dart` | 结果卡/下载卡/消息定位/回到最新/`ScrollablePositionedList` 属于**保留区**，不随改版改 |
| 桥文件、`NaviPane` 的 AI 顶栏隐藏与底栏折叠、`MainPage` 桥接线 | `lib/components/`、`lib/pages/main_page.dart` | 非 AI 页行为必须逐表达式退化为旧值 |

- AI 页顶栏是**单层**：`NaviPane` 的 `buildTop` 在 AI 根页不渲染，页容器 top 预留归零（仅安全区），安全区由 A 的 `AppBar` 承担；`removePadding(removeTop:)` 同步调整。`NaviPaddingWidget` 只在子路由态（`_withPadding`）生效，**不能只改它**。
- 底栏：AI 根页默认收起，进度由 `_NaviPaneState` 持有；A 组只调用桥的拖拽 API，不自己画底栏。

## 手势优先级与规则

从高到低，冲突时高优先：

1. **结果卡/下载卡横滑**（`_KeepContentDrag` 默认 `mouseOnly: false`，对所有指针让位）
2. **输入区整行横滑换页**（阈值 52px，或 24px + 420px/s；认领 8px / `min(12, slop*0.8)`，且 `dx > |dy|*1.35`）
3. **消息区右滑开侧栏**（`mouseOnly: true` 的文字区：触摸可开栏，鼠标让位给拖选）
4. **消息区竖向手势驱动底栏**（跟手 -8 起、行程 /76、松手 0.24 吸附）

- `mouseOnly` 语义只有「文字内容区」用：用户气泡、思考区、助手正文、待发消息卡。**实现为只判 `PointerDeviceKind.mouse`**（与 `preview.dart` 字面一致；触控笔不让位）。
- 触摸开栏能否赢得竞技场取决于「开栏阈值 vs 选区 `kTouchSlop`」：测试必须用细步（96 步）模拟逐帧指针，粗步会得出与真机相反的结论。
- 竖向底栏手势：**短会话/不可滚动列表**走 `_ChromeSwipeDrag` 页面级兜底（只在 `_messageListCannotScroll` 时进竞技场），可滚动时完全让位列表；`OverscrollNotification` 负责边界拖动；`pointer-up`/`onCancel` 兜底收尾。程序性滚动（`dragDetails == null`）一律排除。
- 一次手势只向桥发一次 `end`（`_bottomBarDragActive` 去重），否则宿主会多做一次吸附判定。

## 侧栏（`_ConversationDrawer`）

- 容器仍是 `Drawer`（语义/材质 + 基线测试 `find.byType(Drawer)`、`Navigator.pop` 依赖），视觉是自绘层：跟手 0.32/0.76 栏宽、±420 px/s、220ms `easeOutCubic`、宽 `min(312, 0.86w)`、遮罩 `0.42×reveal`。
- 系统返回靠 `ModalRoute.addLocalHistoryEntry`：开栏即登记，程序化关闭先摘条目再播动画；**取消手势也必须无条件摘条目**，否则会吞下一次返回键。
- 入口统一 `_openDrawer()`/`_closeDrawer()`：`Scaffold.drawer` 已移除，`_scaffoldKey.currentState.openDrawer()` **不再有效**。
- 余额仍走 `AiBalanceClient.fetch()` 只在 `initState` 查一次，四态（加载/成功/unsupported 隐藏/error 红字）保留；禁止写死数值。

## 工具/思考折叠（2026-12-14，112 号）

- **开关注入**：settings 槽 **192**（AI 段预留转正，AI 段 33 活 + 7 预留，预留自 193 起），默认 `'1'`。**读取必须走 `isAiToolRunFoldEnabled`**：老盘上 192 是 `''`（108 号扩容时已存在的空值，不是缺失项），所以 getter 归一化为 **空串 = 开**，与 188 的「空串=关」相反。直接比较 `settings[192]=='1'` 会让升级用户看不到功能。
- **归并规则**（`_mergeToolRuns` / `_isToolRunMember`）：连续成员 = `toolCall` / `toolResult` + 「无正文且 reasoning 非空」的 assistant；`user` / 有正文的 assistant / `error` / `system` / `resultList` / 列表结束都是**边界**。门槛 `>= 2` 才折叠。开关开启时 `_buildDisplayItems` **不再生成 `_ToolGroup`**（run 吸收它，禁止双层折叠）；关闭时完全退回原逻辑。
- **流式**：run 内含 streaming 消息 → 不折；run 尾部紧邻 streaming assistant → 不折（否则正文首字到达那帧 itemCount 突变、布局跳变）。
- **折叠行 `_ToolRunCard`**：文案 = 最后一步样式 + ` · 共 N 步`，行结构必须与 `AiToolResultCard`/`AiReasoningSection` 逐字同构（h3/v7 + icon16 + gap8 + chevron18），否则 chevron 对齐会破。展开后逐条还原，每项仍可单独展开；结果卡的「查看 N 条原始结果」在展开后仍常显（折叠态看不到，属预期）。
- **chevron 对齐**：assistant 分支的水平 padding 只包正文（思考行不再吃 `horizontal 8/20`），使思考行/折叠行 chevron 与工具行一致（手机距屏右 ≈11px）；宽屏因正文有 880 居中栏，**不承诺对齐**。
- **开关切换的锚点**：折叠改变 `_displayItems` 下标，旧的 `_scrollIndexByConversationId` 会静默错位 → 检测到 192 翻转时 postFrame 贴底重排。
- **设置页返回不重建**：`AiChatPage` 是 keepAlive tab，从设置页 pop 回来**不会**自动 rebuild，也不监听 appdata。已复用 `ExploreRouteScope` + `ExploreRouteRestoreMixin` 在 `onExploreRouteRestored()` 里对比 192、变了才 `setState`。新增任何「设置页改完要即时生效」的 AI 项都该走这个接缝。

## 输入区（2026-12-14 对齐 v8 预览）

- **外观**：外壳 `surfaceContainer` + `outlineVariant` 1px + **圆角 18**、无阴影；输入框 `InputBorder.none`；发送是圆形箭头（生成中为暂停图标）。**左右各留 12px**（2026-12-14 用户二次反馈：不贴屏幕边；极端矮 body 时归零）。
- **间距（实测值，改前先看；2026-12-14 多轮真机反馈后定稿）**：
  - `#` 图标相对外壳左缘 **x=10**（`alignment: centerStart` + `padding: start:6`；曾 x=19 贴右、后 x=4 太贴边，最终 10）
  - 选图图标相对外壳左缘 **x=34**，点击区 **28×40**；`#` 点击区 **30×40**；两图标间距 **4px**（曾 20 → 10 → 4）
  - 光标 x 距选图图标右缘 **8px**（曾 22px）；`contentPadding: left:0 / right:12(展开)/36(普通，给右上角展开按钮让位) / vertical:12`
  - 两个图标各包 `Padding(bottom: 4)`，使图标中心与发送按钮（48 高、圆 40 居中）**垂直居中**（Row 是 `end` 对齐，`bottom = (48-40)/2`）
  - 输入框右侧叠加淡色提示「左右滑动切换 tab」（`IgnorePointer` + `Positioned`，不占布局宽度；**仅 `navBridge != null` 且输入为空时显示**）
  - `vertical:12` 参与 1 行=48 的高度换算，**不要动**
- **正文与输入框的间距**：消息列表 `padding.bottom` 为 **52**（2026-12-14 用户反馈正文贴输入框；按「两个悬浮按钮总高一半」= (48+8+48)/2 定）。`top: 46` 仍来自预览（浮动标题避让）。改 padding 前先读「已知坑」里的锚点说明：该 fork 的 `ScrollablePositionedList` 把 padding 拆成 leading/center/trailing 三段，本页只有 trailing 吃 `bottom`，所以改 bottom 只影响末端留白与 `maxScrollExtent`，不影响 index 锚点。
- **自动变高**：普通模式 **5.5 行封顶**（1 行高 48、行高 24、封顶 156，第 6 行露半行后内部滚动）；紧凑模式 3 行；最小 1 行。行高由 `textScaler × bodyLarge.fontSize × (height ?? 1.4)` 换算，不要写死。
- **800ms 双向过渡**：`_kComposerResizeDuration = 800ms` + `AnimatedSize(alignment: topCenter)`。用户明确指定的值，不要为手感缩短。
- **两个必须知道的坑**：
  1. `AnimatedSize` 包 `TextField` 时，Row 里的条件子节点（如加载态隐藏的 `#`/选图按钮）**必须用 `else const SizedBox.shrink()` 占位**，保持子节点数量/类型稳定；否则 `Expanded` 被重建、`AnimatedSize` State 丢失，变高/变矮动画直接不播。
  2. 输入区高度变化会改变消息视口：变矮后若不在过渡结束时补贴底，底部会留白（实测 11px）。用 `_followBottomAfterComposerResize`（100ms 去抖后 `animateTo`），但**不要**在过渡期间直接 `jumpTo(maxScrollExtent)`——懒加载列表的 maxScrollExtent 是估算值，会过冲。
- **极端约束降级**：body 可用高度 < 260px（横屏 + 键盘 + 2x 字号）时输入区降级为 1 行且外壳留白归零，否则 800ms 过渡期间会 `RenderFlex overflowed`。正常尺寸不触发。

## 展开输入面板（2026-12-14，113 号）

- **入口**：**输入框内右上角** `Positioned(top:2,right:2)` 28×28（`Icons.open_in_full`，tooltip「展开输入」，`surfaceContainerHighest` + `CircleBorder`），**仅当输入内容视觉行数 ≥ 4 时显示**（`_composerVisualLineCount` 用 `TextPainter` 按输入框可用宽度算，空串=0、含自动换行与尾随 `\n`；**不要读 `AnimatedSize` 高度**——800ms 动画会滞后）。**不再**在发送按钮右侧占位（第 2 轮已删除）。
- **让位**：普通态 `contentPadding.right = 36`（2 右距 + 28 按钮 + 6 间隙），展开态 `right = 12`；left 始终 0。文字不会被按钮盖住，按钮显隐不改变换行宽度。
- **挂载与层级**：body 顶层 Stack 的 `Positioned.fill` 层，在 `消息区+输入区` 与 `浮动标题` 之后、**侧栏之前**、索引面板之前。**不是 Overlay**。
- **单一编辑器**：`TextField` 唯一，外包 `KeyedSubtree(_composerFieldHostKey)`（GlobalKey），在普通区/面板两处宿主间重挂（同一 Element）；任意时刻只挂一处；另一处**等高占位**（不是 `SizedBox.shrink()`）。切换**不**复制 `.text`、不清选区/composing。`ValueKey('ai-message-input')` 始终在 `TextField` 上。
- **面板结构（第 2 轮）**：**无胶囊外壳**——编辑区（`Expanded`、`expands:true`、`textAlignVertical:top`、左右 16）从顶部起 + 底部一行操作（`#`、选图、发送/停止，无边框）；右上角收起按钮 **32×32 `keyboard_arrow_down` 圆形浅底**（tooltip「收起输入」）；不再有 `close_fullscreen`/底部收起入口（系统返回仍可收起）。
- **高度/键盘**：Scaffold 默认 `resizeToAvoidBottomInset: true` → body 已避让；面板高 = `bodyConstraints.maxHeight`，**不再减 `viewInsets`**。
- **动画**：`_kComposerExpandDuration = 800ms`、`easeOutCubic`；实现是「底部锚定连续揭示」（`Padding.top` + `ClipRect` + 底部对齐 Stack），**不要**改成逐帧改面板自身高度或 `AnimatedSlide`——起始高度不足会 `RenderFlex overflow`，`AnimatedSlide` 会露出顶栏而非操作栏。收起动画结束才卸载层、才置 `_composerExpanded=false`。
- **返回链**：`canPop = promptPanel==null && !indexPanelVisible && !_composerExpanded`；`onPopInvoked` 顺序：侧栏(LocalHistoryEntry) → 提示词弹层 → 展开面板 → 索引面板 → 页面。动画中重复返回不退页。
- **手势**：`_AiComposerSwipe.enabled = navBridge != null && !_composerExpanded`（展开态不切 Tab）；面板不透明层隔离背景点击/手势，消息列表保持挂载。
- **锚点**：展开期间消息列表视口不变（等高占位 + 队列行等高占位）；`_ComposerResizeFollow.onHeightChanged` 在 `_composerExpanded` 时**门控**，动画中不 `jumpTo`。
- **生命周期**：切会话 / 新建 / `deactivate` / `dispose` 强制普通态（不持久化）。**`deactivate` 里禁止 `setState`**（构建期失活会断言）；用静默清字段，重激活由框架 `markNeedsBuild` 保证。
- **错误反馈**：`_buildErrorBanner` 抽出共用；消息列与面板内（顶栏下）各渲染一份——面板不透明，不渲染会把生成错误静默。展开态两份并存（消息列那份被遮住，读屏可能重复）。
- **已知未验证**：真机 IME 重挂后的输入法连接/键盘、t=0 底条连续性、800ms 手感、横屏/短屏/2x 字号下溢出、展开瞬间普通区正在高度过渡时的冻结高度；28×28 入口低于 44/48 最小点击区（按几何取舍）。`_kComposerTinyBodyHeight` 降级分支**未在面板内使用**。

## 已知坑与禁区

- **浮动标题与列表 padding**：列表 `padding` 固定 `top: 46, bottom: 4`（左右 8），不随标题显隐变化——**改 padding 会动锚点语义**；改完必须复跑 `ai_chat_scroll_position_test` / `ai_chat_initial_anchor_workflow_test`。
- **短会话底栏不出来**：先查 `_messageListCannotScroll` 与 `_ChromeSwipeDrag` 是否生效，不要去改 `ScrollablePositionedList` 的 physics/配置。该 fork 在 pending `jumpTo` 后 `canDrag` 可能失缓存（`setCanDrag` 只在 `applyNewDimensions` 触发）。
- **小 Tab 图标被压扁**：`_AiCompactTabs` 用 `Stack + AnimatedPositionedDirectional + 满宽 Row + OverflowBox(18/19)`；不要退回「每格 margin」布局，320 宽 5 Tab 会压到 2.4px。窄屏测试只断言「不溢出」是假绿，必须断言图标宽高与正方形。
- **`main_page.dart` 不要去整体 `dart format`**：该文件在 HEAD 上就有既有风格差异，整体格式化会制造大片无关 diff。
- **`ai_chat_page.dart` 是 5000+ 行单文件**：加手势层/补丁时用 `edit` 精确改动 + 按行号缩进，不要整文件格式化。
- 本项目只允许 debug/profile 构建；真机验证只用 K30 系列、保留数据覆盖安装。

## 测试布局

| 文件 | 覆盖 |
|---|---|
| `test/ai_chat_message_sidebar_v8_test.dart` | 侧栏排布/搜索/余额/开栏手势（触摸开 vs 鼠标不让位） |
| `test/ai_chat_topbar_v8_test.dart` | 顶栏小 Tab/三入口、五档窄屏不溢出、图标不压缩、5-tab@320 |
| `test/ai_chat_floating_title_test.dart` | 浮动标题显隐、短会话/边界驱动底栏、标题不遮首条消息 |
| `test/ai_chat_composer_swipe_test.dart` | 输入区横滑换页阈值、不误触按钮/选字 |
| `test/ai_tool_run_fold_test.dart` | 工具/思考归并折叠：文案与步数、展开逐条、门槛、正文不折、开关关闭、老盘空串、流式不折、chevron 对齐 |
| `test/ai_tool_run_fold_setting_test.dart` | 折叠开关 getter 归一化（`'0'`/`''`/`'1'`/脏值/短盘） |
| `test/ai_composer_style_test.dart` | 输入区外观与几何：外壳左右 12/圆角 18、`#` 图标 x=4、选图图标 x=34（点击区 30×40 / 28×40）、光标距选图图标 8px、图标与发送垂直居中、5.5 行封顶、800ms 双向中间态、发送圆形、滑动提示显隐、展开入口几何 |
| `test/ai_chat_expanded_composer_test.dart` | 展开面板（**13 例**）：展开/收起与 800ms 中间态、TextField 恒 1、往返文本/光标/选区/composing、附件/标签、发送与停止、返回链顺序（含弹层+面板组合）、展开态禁横滑、视口不变、错误反馈、**面板无胶囊结构 + 右上圆形向下收起** |
| `test/main_nav_ai_bridge_test.dart` | 桥生命周期、实时闭包、切页转发、AI 顶栏几何、非 AI 页不变 |
| `test/main_nav_ai_bottom_bar_test.dart` | 底栏默认收起、跟手、240/1200ms、收起中可点 |
| 既有回归 | `ai_chat_index_panel` / `ai_chat_scroll_position` / `ai_chat_initial_anchor_workflow` / `ai_chat_generation_workflow` / `ai_conversation_attachment` / `ai_balance_client` / `ai_reasoning_section` / `main_pane_host` / `explore/main_nav_narrow` / `explore/main_tab_mapping` / `explore/pixiv_bookmark_feedback_navigation` / `explore/popup_navigation` |

> 已知既有失败（与本模块无关，不随本模块改变）：`test/ai_chat_result_list_widget_test.dart` 的「同轮相同内容的两次调用即时保留两张卡」用例，根因在 `lib/foundation/ai/ai_conversation.dart` 的 `simulateToolCallRoundForTesting`。

## 128 号 · 可选的分享广场（2027-01-01）

广场默认不显示。开启后在探索后面插入独立根页。只有显示、合并两个开关同时启用时，主导航才共用一个槽。实际根页和滚动状态仍分开保存，从别的主页面回来时沿用上次选择。再次点选同一槽时先处理子页返回，在根页才能切换。AI 顶部小标签的输入列表始终排除广场，导航索引要映射回实际页面，不能直接拿可见槽号当根页号。

回归入口为 `test/explore/main_tab_mapping_test.dart`、`test/main_nav_ai_bottom_bar_test.dart` 和 `test/plaza_preferences_test.dart`。设置和在线数据的边界见 [分享广场](share-plaza.md)。
