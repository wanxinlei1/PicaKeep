# 阅读器 · 拖条定位与原尺寸 provider 安装

> 核实日期：2026-11-11（06 实施期）。**只覆盖本轮已读代码核实的两个入口**：底部拖条的直接定位路径，以及原尺寸页的 provider 安装路径。阅读器的翻页/章节/预载/缓存其余部分不在本页范围。
> **本页不声明任何测试已通过、也不声明性能收益**：对应文件仅经 `dart analyze` 定向静态检查（reader 侧 0 error），真实 `flutter test` 与设备 profile **均未执行**。
> 2026-11-29 补记：本页原有「拖条定位」「原尺寸 provider 安装」两个入口，另含 2026-11-29 补的「屏幕方向」小节（§十，只记录方向请求与 settings[76] 的当前事实，边界与来源见 [34 号诊断](../计划/round-01/34-诊断-屏幕方向与系统方向锁定.md)）。

## 何时读我

要改底部拖条 `onChanged` 的定位行为、改 `ComicReadingPageLogic.scrubToPage`、或改 `ReaderOriginalPageImage` 的 provider 安装/首帧路径时读本页。改普通翻页、章节跳转、原图解码与来源权威链时**不要**把本页当作依据——那些契约未在本轮核实。

## 一、拖条是专路，不是通用跳页

| 项 | 事实 | 锚点 |
|---|---|---|
| 入口 | 底部 `CustomSlider.onChanged` 每个 move 都调专用入口 | `pages/reader/tool_bar.dart:294-300` |
| 专路 | `scrubToPage(int page)`，与 `jumpToPage` 并列，**不互相调用** | `pages/reader/reading_logic.dart:667` |
| 通用跳页 | `PageControllerExtension.jumpByDeviceType`：`mouseScroll` 用 `jumpToPage` 同步跳，否则 `animatedJumpToPage`；后者在间隔 > 1 时**先同步预跳一页**、再 `animateToPage` 300ms | `reading_logic.dart:4-19`、`:709-726` |
| 章节入口的微任务 | `ComicReadingPageLogic.jumpByDeviceType`（与扩展同名但是不同方法）经 `Future.microtask` 延后到下一微任务再走上面的扩展 | `reading_logic.dart:728-736` |

**铁律**：拖条专用入口不改动通用 `jumpToPage` / `jumpByDeviceType` 的语义；初始定位、普通翻页、章节跳转的预跳/动画/微任务时序保持原样（`scrubToPage` 文档注释亦如此声明，`reading_logic.dart:661-666`）。

**首挂目标（2026-12-10 补，95 计划）**：连续模式首挂由 `ScrollablePositionedList.initialScrollIndex` 直接落到目标项，**不再先构建 index 0（第 1 页）**。此前首帧 target=0，会先构建并请求第 1 页及其后邻页，下一帧才由 `comic_reading_page.dart` 的 `Future.microtask` 追到历史页——这就是"打开后从第 1 页开始请求"的来源。`comic_reading_page.dart:446-453` 的微任务**一行未改**，它现在与首挂落到同一项，属幂等冗余（见 §5 授权）。

## 二、页码映射与连续模式

- 页码是 **1-based**，对外 `clamp(1, length)`；`length <= 0` 直接返回（`reading_logic.dart:668`、`:672`）。
- `PageView` 槽位由 `_pageViewSlot` 统一映射（`reading_logic.dart:630-633`）：`!readingMethod.isTwoPage` 时 `slot = page`；双页时 `singlePageForFirstScreen ? page ~/ 2 + 1 : (page + 1) ~/ 2`。**反向（`isReversed`）不参与该映射**，它只作用于滑条的视觉方向（`tool_bar.dart:291`）。continuous 是**另一条分支**，不走 `_pageViewSlot`，直接 `index = page - 1`。
- 连续模式改用 `itemScrollController.jumpTo(index: page - 1)`（`reading_logic.dart:690-694`），与 `PageView` 分支互斥。

### `readerInitialPage`（2026-12-10 补，95 计划）

| 项 | 事实 | 锚点 |
|---|---|---|
| 语义 | **1-based** 页码，本次会话"打开到哪一页"；**不做 `-1`**（双页/连续共用该字段，`-1` 只在连续模式传参时做） | `reading_logic.dart` `readerInitialPage` 字段 |
| 初值 | 构造时等于已归一的 `initialPage`（`<=0` 先归 1） | `reading_logic.dart` 构造函数 |
| 唯一读取点 | continuous 分支 `initialScrollIndex: math.max(0, readerInitialPage - 1)` | `image_view.dart` continuous |
| **生效前提** | `ScrollablePositionedList.initState` **先读 `PageStorage`、再回落到 `initialScrollIndex`**（vendored `:281-282`）。当前 route 内没有 `PageStorageKey`，所以本字段生效；若日后在 route 根部包 `PageStorage` 或加 `PageStorageKey`，旧位置会**静默覆盖**本字段——届时必须一并检查这里 | `scrollable_positioned_list.dart:281-282` |
| **不变量** | **必须非 final**，且**每一处"重置到第 1 页"的路径都要同步置 1**：`reload`、`jumpToNextChapter`、`jumpToChapter`、`jumpToLastChapter`、`refresh_`（各在重建 `PageController(initialPage: 1)` 的同一函数内，**先置 1 还是先建 controller 不限**），以及 `reading_settings.dart` 切换阅读模式处 | 上列 6 处 |
| 为什么 | 换章/刷新/切模式会让 `image_view` 重建、`ScrollablePositionedList` 重新 `initState`（continuous body 的 `ValueKey('continuous:${order}')` 也随章节变化）；若仍留旧页码，新章节会错误地打开到历史页 | — |

> 新增"重置到第 1 页"的路径时**必须**同时写 `readerInitialPage = 1;`，否则连续模式会在该路径后跳回旧页码。这是本字段唯一的防回归约束。

### 拖条期间的预载窗口（2026-12-10 补，95 计划）

| 项 | 现状 | 锚点 |
|---|---|---|
| 普通翻页 | `set index` → `_scheduleOriginalPreloadWindow()` → **post-frame** 提交，原样未改 | `reading_logic.dart` `_scheduleOriginalPreloadWindow` |
| 拖条专路 | `scrubToPage` 的 try（**包住 `length <= 0` 早退**）期间 `_scrubPreloadDebounce = true`，`set index` 改为 150ms 防抖；**到期直接提交，不再套 post-frame**（静止后没有下一帧，post-frame 永不执行） | 同上；常量 `_preloadWindowDebounce` |
| 定位不受影响 | 防抖只推迟**预载提交**，`jumpToPage` / `itemScrollController.jumpTo` 仍在每个 move 立即执行 | `scrubToPage` |
| 窗口为 0 时 | `_originalPreloadCount <= 0` 不排计时器、退回 post-frame（**不创建 provider 这一点与原行为相同**；差异仅在"跳过旧登记清理"——只有会话中途把 `settings[28]` 改成 0 时才可观察。这样也避免退出阅读器时留下无人消费的挂起 Timer） | 同上 |
| Timer 取消 | `dispose()` **与** `abortActiveImageLoads()` **两处**都必须 cancel（abort 可能早于 dispose） | `_cancelOriginalPreloadWindow` |
| 旧登记清理 | 每次提交前先 `toList()` 再对所有"不属于新窗口"的 key 调 `detach`；`detach` 只摘监听、**不取消传输**（可见页仍有自己的 listener） | `_precacheOriginalWindow` |
| 不改的部分 | 窗口公式（只向后 `count = settings[28]` 页）、`settings[28]` 语义、8 连接上限、`resolvePageSource` | — |

## 三、去重条件是"身份一致且实际到位"

`scrubToPage` 只有在**四个身份项一致**（`reading_logic.dart:676-679`）且**当前确实到位**（`:680-683`）时才跳过移动：

1. `_scrubSlot == slot`（同一**精确**槽位）；
2. `_scrubOrder == order`（章节/数据顺序未变）；
3. `identical(_scrubController, controller)`（控制器未被替换）；
4. `identical(_scrubData, data)`（阅读数据对象未替换）；
5. **且**当前确实"已在位"：`_pageViewIsAtScrubSlot` 要求 `hasClients`、`hasPixels`、`hasContentDimensions`、**未在滚动**、且 `page` 与槽位差值 ≤ 1e-6（`reading_logic.dart:635-644`）；连续模式用 `_continuousIsAtScrubPage` 要求 `itemScrollController.isAttached`、`scrollController.hasClients`、**未在滚动**、目标条目 `itemLeadingEdge` 的绝对值 ≤ 1e-6，**且该条目与视口相交**（`itemTrailingEdge > 0`，`reading_logic.dart:646-659`）。

**注意**：判断"在位"用**精确比较**而非 `round()`，因为 `round()` 会把半页拖动误判为到位，并让旧的 drag/ballistic 继续滚走（源码注释 `reading_logic.dart:642`）。同槽位的**另一页码**仍必须更新 `index`，去重不能连 `index` 一起省（`reading_logic.dart:706`）。

## 四、每个合法事件先失效章节手势

`scrubToPage` 一进入就调用 `invalidateContinuousChapterGesture()`（`reading_logic.dart:671`），**在去重判断之前**。原因：父 `Listener` 会先为 footer 的 down 建立章节手势；即使是同目标 move，也必须先取消，否则章尾上拖会积累 release 进度并误进下一章。

**不要**把这次失效挪到去重之后，也不要因为"目标没变"就跳过它。

## 五、失败与未挂载可重试

移动前先把 `_scrubSlot/_scrubOrder/_scrubController/_scrubData` 置空，只有真正执行了 jump（`moved == true`）才写回（`reading_logic.dart:684-704`）。因此：

- 未 attach（`itemScrollController.isAttached == false`）或 `pageController.hasClients == false` 时不记成功；
- `jumpToPage` 抛错时不记成功；
- 下一次相同目标仍会重新尝试，不会被去重逻辑永久挡住。

## 六、原尺寸 provider 安装

| 项 | 事实 | 锚点 |
|---|---|---|
| 工厂类型 | `FutureOr<ImageProvider> Function(StreamImageAbortSignal)`，**保留 FutureOr** | `pages/reader/reader_original_page_image.dart:10`、`:25` |
| 唯一调用 | 在 `ReaderImageObservation.run` 的 observation zone 内**只调用一次** `loadProvider` | `reader_original_page_image.dart:196-198` |
| 同步对象 | `loaded is ImageProvider` 时**同一 turn 直接安装**并开始监听，不额外 await 一个 microtask | `reader_original_page_image.dart:199-200` |
| 真 Future | 否则 `await loaded` 后再安装 | `reader_original_page_image.dart:202` |
| 安装守卫 | `_installProvider` 先判 `_current(generation)`，迟到结果不写控件树 | `reader_original_page_image.dart:128-129` |

**为什么同步分支重要**：工厂只构造 provider 对象时，真正的 IO 发生在之后的 resolve。若对这样的对象仍 `await`，安装会被推迟一个 microtask，暖的 SDK 条目就无法在挂载后的首帧上屏，页面会多闪一帧占位（源码注释 `reader_original_page_image.dart:191-195`）。**这是"不额外多等一个对象 turn"，不是"消除 IO 或解码"**——真实 IO/解码仍异步，本页不声明任何毫秒级收益。

**守卫仍然齐全**：`generation`（`_current`）、`mounted`、abort（`StreamImageAbortSignal`）、以及后续 `_watch` 阶段的 `decode` 阶段标记都保留（`reader_original_page_image.dart:121`、`:167`、`:225-229`）。原尺寸 provider 的 lease/verify/abort/codec drain 未在本轮改动范围内。

## 七、configuration 为 null 时不在 initState 里 setState

`_installProvider` 若发现 `_configuration == null`（仍在 `initState`，首帧未构建），**只赋值字段并直接返回**，不调用 `setState`；由 `didChangeDependencies` 在配好 `ImageConfiguration` 后启动图像流（`reader_original_page_image.dart:130-137`、`:209-215`）。

**不要**改成在 `initState` 里 `setState`，也不要为"更快"提前 `resolve`——此时还没有可用的 configuration。

## 八、本轮刻意不做

- **不新增预热窗口、不扩大图片缓存预算**，不把自动重试改成周期轮询。
- **不改**原图底层、多帧处理、来源权威与各适配器既有的 `resolvePageSource` / 下载直读分支。
- **不改**通用 `jumpToPage` / `jumpByDeviceType` / 章节入口。

## 九、验证状态（务必按此引用）

- 静态：`dart analyze` 四个冻结文件（`reading_logic.dart`、`tool_bar.dart`、`reader_scrub_workflow_06_test.dart`、`reader_continuous_boundary_test.dart`）在 round2 为 **0 error / 0 warning / 3 info，exit 0**；最终 2 文件为 **0 issue，exit 0**。R/R2 各自获得 **Sol + DS 两路独立静态接受**。
- **未执行**：真实 `flutter test`（本轮 Flutter 动态整体未跑）、设备验证、3×30s profile 与 10 轮资源收敛。
- 因此本页**只是已核契约的记录**，不代表拖条手感或首帧表现已达标；用户可见效果仍需真机验收。
- 2026-12-10（95 计划）：`flutter test test/reader_scrub_workflow_06_test.dart` 实测 **24 passed / 0 failed**（原 21 项 + 95 新增 3 项）；`dart analyze lib/pages/reader` **No issues**。三个新增用例均先确认过红（分别关掉 `initialScrollIndex`、`_scrubPreloadDebounce`、旧登记清理），再转绿。**真机请求顺序（计划 V6）仍未采**，本页首挂/预载两条契约目前只有自动化证据。

## 十、屏幕方向（2026-11-29 补）

| 项 | 事实 | 锚点 |
|---|---|---|
| 设置槽 | `settings[76]`：`"0"` 禁用（默认，由工具栏按钮控制）、`"1"` 横屏、`"2"` 竖屏 | `base.dart:137`、`reading_settings.dart:249-271` |
| 进入阅读器 | 76=1 → 横屏、76=2 → 竖屏；**76=0 不发方向请求**（继承上一次 Activity 请求） | `comic_reading_page.dart:360-368` |
| 退出阅读器 | 无条件 `DeviceOrientation.values`（FULL_USER）；76≠0 时再设一次（重复） | `:392`、`:417-419` |
| 工具栏三态 | 仅 `App.isAndroid && settings[76]=="0"` 显示；竖屏→横屏→FULL_USER；状态只在 `logic.rotation`，不入 settings | `tool_bar.dart:129-165`、`reading_logic.dart:524` |
| 平台语义 | 只走 `Activity.setRequestedOrientation`：Activity 级、不持久、不写系统设置；Manifest 与安装包无 `WRITE_SETTINGS`/`WRITE_SECURE_SETTINGS`/`CHANGE_CONFIGURATION`，全仓无 `Settings.System` 写入 | [34 号诊断](../计划/round-01/34-诊断-屏幕方向与系统方向锁定.md) §2–§3 |
| Android 16 | targetSdk 36 且大屏（官方口径 smallest width ≥600dp）时平台忽略方向请求；dev1（sw411dp）不受影响 | 34 号 §3.1 |

> 2026-11-30 补充：系统侧 `adb shell monkey` 启动应用会触发写 `accelerometer_rotation=1`（方向锁定关闭）；普通 `am start`/亮屏/解锁不触发；与本页方向请求无关，证据见 [34 号诊断](../计划/round-01/34-诊断-屏幕方向与系统方向锁定.md) §8。

## 十一、相关

- 计划与证据：[06 计划](../计划/round-01/06-计划-统一缓存体验优化与收藏分组.md)（S6、§6 验收与 §6.1 性能门槛）。
- 封面侧观察边界见 [covers.md](covers.md) 的「06 诊断观察」；模块总入口见 [00-总览.md](00-总览.md)。

## 十二、阅读模式与按来源单页默认（2026-12-02 补）

> 依据 [41 号计划](../计划/round-01/41-计划-阅读器设置持久化修复.md)。此前"按来源临时改 `settings[9]` 后退出还原"的实现已移除，以下是修复后的现状。

| 项 | 现状 | 锚点 |
|---|---|---|
| 存储位置 | **非 Pixiv 来源**存全局 `appdata.settings[9]`，取值 `'1'..'6'`，默认 `'1'`（从左至右），只由设置面板写入；**Pixiv 来源**存独立 prefs 键 `pixiv_reader_page_mode`（内存镜像 `appdata.pixivReaderPageMode`，默认 `'1'`），不占 settings 槽、不参与布局迁移、不随 `.picadata` 导出 | `base.dart` `pixivReaderPageMode`/`setPixivReaderPageMode`、`reading_settings.dart` `setValue` |
| 六档 | `ReadingMethod { leftToRight, rightToLeft, topToBottom, topToBottomContinuously, twoPage, twoPageReversed }`；方向编码在模式值内（`'2'`/`'6'` 反向） | `reading_type.dart` |
| 读取入口 | 统一走 `ComicReadingPageLogic.readingMethod` → `_effectivePageMode`：Pixiv 取 `appdata.pixivReaderPageMode`（**忽略 `sessionPageMode`**），其余取 `sessionPageMode ?? appdata.settings[9]`；构造初始页与 `readingMethod` 共用同一取值 | `reading_logic.dart` |
| 会话派生 | 仅非 Pixiv 仍用 `readerSessionPageModeFor(...)` 派生（返回 `null`＝沿用全局）；**Pixiv 的派生值不参与取值**，改由独立 prefs 驱动。**只派生、不写 `appdata.settings`** | `reading_type.dart`、`comic_reading_page.dart` |
| 判别口径 | `readerSourcePrefersSinglePage` **仅 `ComicType.pixiv` 返回 `true`，其余一律 `false`**（2026-12-06，41 §11）。other 桶的 `readerReadingIsComic`/`custom_`/`local_album` 早退与 `return !(hasEp && eps.length>1)`「最后兜底单页」已删除；`readerReadingIsComic` 本身保留（画质开关用）。 | `reading_type.dart` |
| 保留单页默认的来源 | **仅 Pixiv 在判据侧保留 `true`**（但其阅读器已改读独立 prefs）；**所有非 Pixiv 来源**（远程库单话/图集、图片收藏、venera 导入 `sourceKey='other'` 条目、`ComicType.other` 兜底桶、本地图集/本地压缩包、Komiic/copy_manga/`custom_*`/具名源等）一律共用公共 `settings[9]`，不再有任何「按来源默认单页」的兜底 | 41 §11、72 号计划 |
| 铁律 | 页面层**禁止**直接改写全局 `settings[9]`：非 Pixiv 显式选择先写 `settings[9]` 并 `writeData()` 再 `clearSessionPageMode()`；**Pixiv 显式选择只调用 `appdata.setPixivReaderPageMode(...)`，绝不写 `settings[9]`**，并执行与旧控制器重置序列等价的逻辑重置使新值立即生效 | `reading_logic.dart`、`reading_settings.dart` |
| P2 落盘 | 「首页显示单张图片」写 `implicitData[1]` 后必须调 `writeImplicitData()`（`writeData()` 不写 implicitData） | `reading_settings.dart`、`base.dart:354-357` |

### Pixiv 独立阅读模式（2026-12-06 按 72 号计划落地）

- **契约**：Pixiv 使用独立阅读模式 `pixivReaderPageMode`（默认 `'1'`），与公共 `settings[9]` **完全隔离**——改 Pixiv 不写公共、改公共不影响 Pixiv；除 Pixiv 外所有来源共用公共值。
- **存储与失败处理**：独立 prefs 键 `pixiv_reader_page_mode`；`setPixivReaderPageMode` 先改内存让本会话立即生效，写盘失败回滚内存并记 `LogManager` error。冷启动由 `readDeferredData()` 预加载，无键回落 `'1'`（存量用户无需迁移）。
- **生效路径**：`ComicReadingPageLogic._effectivePageMode` 对 Pixiv 直接取 `appdata.pixivReaderPageMode`（忽略 `sessionPageMode`），构造初始页与 `readingMethod` 同源，保证「面板切换即生效、页码按新模式重算」。
- **面板写入**：`ReadingSettings.setValue` 按 `comicType == ComicType.pixiv` 分流——Pixiv 调 `setPixivReaderPageMode`，其余写 `settings[9]`；两条路径都执行同一套控制器重置（`clearSessionPageMode`/关面板/`index=1`/`PageController(initialPage:1)`/清 PhotoView 控制器/`update`）。
- **面板显示**：有 `ComicReadingPageLogic` 时副标题与选中项由 `logic.readingMethod` 派生，Pixiv 自动显示独立值；无 logic 的独立 pump 无法感知 prefs，回退 `settings[9]` 属可接受降级。
- **不随导出**：`pixiv_reader_page_mode` 不进入 `.picadata`（与 `implicitData`/`localTagClickMode` 同类设备级偏好），换机/恢复备份后回落 `'1'` 为既定取舍。

## 十三、请求优先级与并发（2026-12-10 补，96 计划）

> 依据 [96 号计划](../计划/round-01/96-计划-阅读器请求优先级与并发治理.md)。**只覆盖经 `OnlineImageManager` 下载的源**（picacg/EH/NH/komiic/Pixiv/JM）；declarative 内置源走自己的 `HttpClient`、JS 源丢弃 `abortSignal`，两者**不在本门内**。

### 13.1 两个上限，分工不同

| 层 | 值 | 作用 | 锚点 |
|---|---|---|---|
| socket 连接池 | `maxConnectionsPerHost = 16`（常量 `_maxConnectionsPerHost`） | **只是安全阀**，与门默认并发一致；`logDio` 同时承载封面/列表/搜索，设更高只会把无关 HTTP 的连接数也放大 | `network/app_dio.dart` |
| 应用层请求门 | `maxConcurrent = 16`、`maxQueued = 21` | 真正决定"同时在传多少页、谁先传" | `network/online_image/online_image_manager.dart` `ReaderImageRequestGate` |

`maxQueued` 公式：可见页上限 8 + `max(预载窗口 5, settings[28])` + 滚动余量 8 = 21。`sharedDownloadDio` 是**另一个** `HttpClient`，下载侧并发由它自己的信号量管，本门不动它。

### 13.2 门只挂在传输层

- 挂载点：`_download` 内、`_dio.get` **之前**；槽位在 `finally`（与 `_dio.get` 同一个 try）归还，覆盖"等头 + 读体"整段。
- **不进门的请求**：缓存命中、`_inFlight` 复用消费者（非 owner 永不进 `_download`）、本地文件/压缩包页源。所以封面、预览等调用方不传优先级参数时行为与改造前完全一致。
- 排序键 `(priority, distance, 入队序号)`：`priority` 0=可见 / 1=窗口内预载 / 2=滚出；`distance = |page - 当前焦点页|`。
- **`acquire` 的 drain 是延迟到当前微任务**的：若在 `acquire` 里同步 drain，槽位空着时第一个入队者立刻被授予，随后入队的可见页只能排在它后面——"可见优先"永远不成立。`release()` 与 `ticket.update()` 仍然**立即** drain。

### 13.3 三档优先级与"降级不取消"

| 行为 | 触发 | 做什么 |
|---|---|---|
| 提权 | `_acquire` 命中 `_inFlight`（滚回同一页） | 改 `priority/distance` 并**必须**调 `gateTicket.update(...)`，否则排队项永不提权 |
| 降级 | `setReaderFocus(epochKey, page)`：滚出视口 | **只改字段 + `update`**；`distance==0`→0、`≤ 5`→1、其余→2 |
| 淘汰 | 排队数 > `maxQueued` | 淘汰 `distance` **最大**的排队项（同距离则后来者先走），`onEvicted` → 取消传输 → 该页 `cancelPage()` |

**铁律**：降级**绝不** `cancelToken.cancel`。滚回来时"已完成→立刻显示、在传→等它跑完、排队→提回队头"都依赖它。

### 13.4 淘汰/切章都不得自己 `_inFlight.remove`

淘汰与 `dropReaderEpoch` 只做两件事：`ticket.evict()` / `cancelToken.cancel` + 页控件 `cancelPage()`。`_inFlight` 的移除**统一交 `_download` 的 `finally`**（带 `identical` 守卫）。若清理侧自行移除，随后 `_acquire` 的"已取消则等旧 future 收敛再递归重入"会新开一个传输，与未收敛的旧写者并发写同一个 `.part` → `cacheLeaseConflict` → 页面报"加载失败"。

### 13.5 切章纪元

- `epochKey = sourceKey|downloadId|id|ep|orderEpoch`，**不含 URL**（直链会随签名刷新）。
- `orderEpoch` 在 `jumpToNextChapter` / `jumpToChapter` / `jumpToLastChapter` / `refresh_` 自增，且**必须在改 `order` 之前**调 `dropReaderEpoch(old)`（新键已含 `order`）。`reload()` 全库无调用点是死代码，刻意不挂。
- 增加新的"切章/刷新"入口时**必须**同样走 `_rotateReaderEpoch()`，否则旧章排队项会一直占着 `maxQueued`。

### 13.6 焦点来源

| 模式 | 焦点来源 | 说明 |
|---|---|---|
| 连续 | `itemScrollListener.itemPositions` 的首个可见项 | **不用 `set index`**（它每次都会同步排预载窗口，可重入）；滚动中即时发，滚动 `真→假` 时再补发一次 |
| 单页/双页 | `onPageChanged` → `logic.publishReaderFocus(i)` | 紧跟 `index` 赋值之后 |

焦点通知**不排 Timer**：滚动静止补发已由 `isScrollingNotifier` 覆盖，留挂起计时器只会在 widget 测试里变成"退出后仍有人在工作"的失败。

## 十四、取消静默化契约（2026-12-10 补，96 计划 P0）

**契约：取消不是失败。** 被取消 / 被淘汰 / 切章清理的页必须回落到与加载中同款的**占位**，绝不出现「图片暂时无法打开，请重试」；真实失败仍必须显示重试。

| 项 | 事实 | 锚点 |
|---|---|---|
| 两个信号 | `_abort`（路由级，沿用 `widget.abortSignal`）与 `_pageAbort`（本页专职，淘汰用）互不覆盖 | `reader_original_page_image.dart` |
| 判据 | `_cancelled = _pageAbort.isAborted \|\| widget.abortSignal?.isAborted` | 同上 |
| `_failed` | `delay == null && _cancelled` 时**清 `_provider`** 并回落占位，不写 `_error` | 同上 |
| `errorBuilder` | 两处都按 `_cancelled ? _pending : _failure` 返回 | 同上 |
| `cancelPage()` | **只 abort `_pageAbort`，不清 `_provider`、不 detach** | 同上 |
| dispose 判据 | 仍按"本页是否无外部上游"决定是否 abort `_abort` | 同上 |

**两条必须记住的坑**：

1. **`_failed` 首行不能直接 `if (_abort.isAborted) return;`**。`errorBuilder` 会无条件渲染；一 return 就变成"`_provider` 非空、`_error` 为空"，`Image` 每帧复读同一条 error 流 → 永久空白 + 每帧重试。正确做法是**清掉 provider 让 build 回落占位**。
2. **`cancelPage()` 不能自己清 `_provider`**。清了就再也收不到底层那条失败回调，`errorBuilder`/`_failed` 的取消分支永远走不到——测试会"通过"，但静默化从未执行。保留 provider，让真实失败照常到达再由 `_failed` 判 `_cancelled`。

> 验证：`test/reader_scrub_workflow_06_test.dart` 的 V0 用例做过红-绿（把 `_failed` 的 `_cancelled` 判定临时关掉后，该用例会报"出现了重试按钮"）。

## 十五、页源侧只保留 `onEvicted`（2026-12-10 补，96 计划修复轮）

`DeferredReaderPageSource` 上**只有**一个与请求门相关的可选字段 `onEvicted`（可变，构造后可补设）。排队用的 `priority` / `distance` / `epochKey` **不落在页源对象上**：它们在 `networkPageSource` 的 opener 闭包里直接捕获并传给 `getImageFile`。

> 曾经有一版加了 `ReaderPagePriorityAware` 接口 + 5 个 `reader*` 字段 + `withReaderPriority()` 复制构造，但那些字段**全库从未被读取**（页源不调用它，闭包已经带了参），属于死抽象，已删除。新增排队参数时请走闭包，不要再往页源上挂字段。

## 十六、JM 在途背压契约（2026-12-10 补，97 计划）

> 依据 [97 号计划](../计划/round-01/97-计划-阅读器图片加载优化.md)。只覆盖 JM 完整页链路（`JmPageLoader`），**不涉及** `OnlineImageManager` 的请求门（96 计划）与其它源。

- **上限**：`JmPageLoader.maximumPending = 48`（原 32）。`_transfers` 同时计入「已准入未启动」与「在途」，真机滑到底实测 39 个唯一页号，48 覆盖该场景；它也是背压出问题时的零风险回退档位。
- **准入是信号量，不是长度判断**：`load()` 在 `_transfers[key]` 未命中时先 `await _acquireSlot(abortSignal)`；有名额立即返回，无名额挂起。`whenComplete` 在 `_transfers.remove` 之后 `_releaseSlot()`，成功/失败两条路径共用。
- **【红线】等待者绝不进入 `_transfers`、绝不递增名额计数**。等待者若在 `_acquireSlot` 里写 `_transfers` 或 `_slots`，`maximumPending` 个等待者会自己填满预算，彼此永锁。实现上 `_slotWaiters` 与 `_transfers`/`_slots` 完全分离；V2 用例在 5 个等待者期间断言 `debugPendingTransferCount` 恒为 1。
- **等待后必须重查表**：`await _acquireSlot` 之后重新读 `_transfers[key]`；等待期间同 key 可能已被另一路建好，命中则复用并立即归还名额，绝不重复建 transfer。
- **超时 60s**：`defaultSlotTimeout = 60s`，超时抛既有 `ImageWorkQueueExceeded` 并标 `ReaderImageReason.queueFull`。`_produce` 无内建超时，单页重组（isolate）叠加 dio 接收超时可能 >30s，30s 会产生假 queueFull。
- **lane 字段**：`ImageWorkQueueExceeded(ImageWorkLane.execution, ...)` 在此处只是沿用既有异常契约，**不代表** `ImageWorkScheduler` 的 lane；JM 页准入有自己的名额计数（不要把 `reader_failure_diagnostics.dart` 的 `ImageEngineQueueExceeded` 分支混进来）。
- **验证**：`test/jm_page_backpressure_test.dart` 的 V1–V6；V2 做过红-绿（故意让等待者写 `_transfers` 时 `Expected: <1>, Actual: <6>`，撤销后全绿）。
