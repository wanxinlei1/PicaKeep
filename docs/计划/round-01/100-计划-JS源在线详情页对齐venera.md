# 100-计划-JS源在线详情页对齐venera（信息区与页面预览）

- 状态：**进行中**——信息区与页面预览两条线已完成代码与自动化；§12（2026-12-15）修复 EH 内置源预览裁切并把通用预览改为贴边布局，待真机复验。
- 类型：计划
- 涵盖：**JS 自定源在线详情页**的「信息」区（标签翻译、星级评分、上传时间）与「页面预览」区（内置源 eh 的加载/裁切 bug、视觉复刻 venera 网格、JS 源接入预览）。**不含**：详情页头部（封面/标题/操作栏）、章节区、推荐区、评论区。
- 创建时间：2026-12-11
- 关联计划：`77-计划-JS源页面与接入点.md`（JS 详情页骨架 `JsComicPage` 由它建立）；`91-计划-在线搜索页对齐venera源chip与搜索选项.md`（同一轮 venera 对齐，主题是搜索页，本计划是详情页）
- 编号说明：round-01 已用到 99，本计划取 100

---

## 1. 问题

用户并排对比 venera 与本仓后提出：

1. **JS 自定源详情页「没有标签翻译，也没有类似内置源一样的功能」**——同一个作品，venera 里标签显示中文（`语言 / 汉语 / 翻译`、`女性 / 阿黑颜 / 巨乳`…），本仓 JS 源显示原始英文（`language / chinese / translated`、`female / ahegao / big breasts`）。
2. **星级评分与上传时间缺失**——venera 有 `4.79` 五星与 `2026-08-16 10:23`，本仓 JS 源没有。
3. **内置源 eh 的「页面预览」有问题**：图片加载不出来 / 一直转圈 / 显示「预览裁切不可用」。
4. **预览样式不对**：格子小、底色怪，想要 venera 那种网格。
5. **JS 源详情页没有预览区**，要求接进去。

## 2. 差距取证

### 2.1 信息区

| 项 | venera | 本仓内置源 | 本仓 JS 源（改前） |
|---|---|---|---|
| 标签翻译 | `comic.enableTagsTranslate` 为 true 时翻（ehentai / hitomi / nhentai 声明 true；goda / happy / hcomic / kavita / komga / lanraragi / mh1234 / mh18 / mxs 声明 false；未声明默认 false） | `OnlineComicTagsSection(enableTagTranslation: ...)` 已支持 | **完全不解析该声明，不翻译** |
| 星级 | `ComicDetails.stars`（`double?`）→ 5 星图标 + `toStringAsFixed(2)`，可点击评分（需源实现 `comic.rateComic`） | eh 用 `_EhRatingSection`（`eh_comic_page_v2.dart:841`），可点击写入 | **`JsComicDetail` 无 `stars` 字段** |
| 上传时间 | `ComicDetails.uploadTime` → `Upload Time` 行 | 各有渲染 | **`JsComicDetail` 无 `uploadTime`**（只有 `updateTime`） |

来源：venera `lib/foundation/comic_source/models.dart:139`（`ComicDetails`）、`lib/pages/comic_details_page/comic_page.dart:630-696`（信息区渲染）、`lib/foundation/comic_source/parser.dart:165`（声明解析）。

### 2.2 页面预览

| 项 | venera | 本仓（`BoundedComicPreview`） |
|---|---|---|
| 布局 | `SliverGrid` + `SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 200, childAspectRatio: 0.68)` | `Wrap`，按 `constraints.maxWidth / 112` 算列数 |
| 单元 | `Padding(4/8)` → `Column[Expanded(圆角 8 + `Border.all(outline)` + `BoxFit.contain`), SizedBox(4), Text(页码)]` | `AspectRatio(0.7)` 图 + `SizedBox(height: 48)` 放「第 N 页」 |
| 加载 | 滚到底自动 `loadNext()`，连续滚动 | **一次 12 张 + 「上一批 / 下一批」按钮** |
| 标题 | `Preview` | `页面预览` |
| 分页来源 | 源的 `comic.loadThumbnails` 返回 `{thumbnails, next}` | `ComicPreviewDocument.next`（EH 走 HTML 缩略图文档解析） |

来源：venera `lib/pages/comic_details_page/thumbnails.dart`（全文 169 行）、本仓 `lib/components/bounded_comic_preview.dart`。

### 2.3 eh 预览的已知保守设计

`lib/foundation/comic_preview.dart:124-127` 的注释（事故背景）：

> Geometry is only trusted when the page's own inline CSS proves it; a shared sheet without a proven crop is rejected instead of being painted whole. Absolute page-number inference is not enabled here because the real site markup has not been captured.

EH 缩略图有两种形态：
- **独立图**：`#gdt a > img[src]`，可直出；
- **雪碧图**：多个 `<a>` 共享一张 `background-image`，靠 `background-position` + 容器宽高裁切。

第二种在拿不到可靠几何（宽高缺失、`background-size` 比例不一致、按绝对页码推断）时**故意拒绝**绘制 → UI 显示「预览裁切不可用」。这个保守策略本身是对的（画整张雪碧图会把相邻页错画成一页），**但「拒绝」不应表现为「无限转圈」**。

## 3. 方案

分三条独立线，文件边界互不重叠，可并行：

### A 线：信息区对齐（子代理 `info-align`）

- 安装期读 `comic.enableTagsTranslate` → `JsSourceRecord.declaredTagsTranslate`（false 不写 JSON，读侧缺省 false）；`copyWith` 带上；运行期 accessor 供 UI。
- `JsComicDetail` 增加 `stars`（`double?`，容错解析 num/int/字符串/缺失）与 `uploadTime`（空串归一 null）。
- JS 详情页：
  - 星级用 `buildInfoDetails` 或 `buildCustomSection` 渲染 5 星 + `toStringAsFixed(2)`，**只展示不写入**（写入需要源实现 `comic.rateComic`，本轮不做）；
  - 上传时间进信息区一行；
  - `JsTagsSection` 加 `enableTranslation`，只在声明为 true 时翻（`tagTranslateCategory` / `tagTranslateWithNs`）。

### B 线：页面预览修 bug + 复刻样式（子代理 `preview-rework`）

- 修「无限转圈」：加载失败必须有失败态 + 重试，不能停在 `CircularProgressIndicator`。
- 雪碧图裁切：把真实 markup 里存在的几何证据解析出来；证据不足仍拒绝绘制，但**要给出明确文案**而不是转圈。
- 视觉改成 venera 网格：单元最大 200、比例 0.68、圆角 8 + outline 边框、图下页码、连续滚动（去掉分批按钮）。
- 现有防护全部保留：scope 校验、abort 取消、解码尺寸上限、裁切校验、错误态。

### C 线：JS 源接入预览（B 线落定后做）

- `JsComicDetail` 增加 `thumbnails`（`List<String>?`，对应 venera 的 `comic.loadInfo` 返回值 `thumbnails`）。
- 支持 `comic.loadThumbnails(id, next)` 分页（venera `parser.dart:1096` 的 `Res(List<String>, subData: next)` 形态）。
- JS 详情页用 `BoundedComicPreview`（B 线改造后的版本），把 `List<String>` 的 URL 列表适配成 `ComicPreviewDocument`。

## 4. 验收

| 线 | 验收点 |
|---|---|
| A | `dart analyze lib` 干净；`declaredTagsTranslate` 往返正确（true 存 / false 不存 / 缺省 false）；`stars` 四种输入形态解析正确、缺失为 null；`uploadTime` 空串归一 null；4.79 渲染 5 图标 + 文本 `4.79`；翻译开关为 true 时显示中文、false 显示原文 |
| B | `dart analyze lib` 干净；现有预览测试全绿（改动断言需逐条说明理由）；新增失败态/新网格几何/分页仍工作三组用例 |
| C | JS 源详情页出现预览网格；滚到底能翻页；点缩略图跳到对应页 |

**真机待验**（三条线都是）：装 K30 系列保留数据，用一个声明了 `enableTagsTranslate: true` 的 JS 源（ehentai.js / nhentai.js）看标签是否中文；看星级与上传时间；看 eh 原生详情页预览是否出图、样式是否与 venera 并排一致；看 JS 源详情页是否有预览。

## 5. 风险

1. **雪碧图裁切可能无解**：如果真实 EH markup 确实不含足够几何（容器宽高都在 CSS 里、`background-position` 用百分比而非 px），解析器无法可靠裁切。此时保底是「明确文案 + 重试」，不能强行画整张。
2. **`enableTagsTranslate` 老源读不到**：已装的 JS 源索引里没有该字段 → 一律按 false，这些源不翻译。要翻需重装。这是有意的取舍（不做运行期懒探测迁移），与 77 §10 的账号能力探测**不同**（那个是入口可见性，影响更大）。
3. **JS 预览的 URL 形态各异**：venera 的 `thumbnails` 是纯 URL 列表（无页码/无裁切信息），与本仓 `ComicPreviewEntry`（含 `pageNumber` / `crop` / `sharedSheet`）不是一一对应。C 线要用「数组下标 + 1 = 页码」的映射，并在注释里写清这个假设。

## 6. 相关文件

- A 线：`lib/comic_source/js_source/{models,store,sources,runtime_ops}.dart`、`lib/comic_source/comic_source.dart`、`lib/components/js_comic_detail_sections.dart`、`lib/pages/online_comic/js_comic_page.dart`
- B 线：`lib/components/bounded_comic_preview.dart`、`lib/foundation/comic_preview.dart`、`lib/pages/online_comic/{eh_comic_page_v2,declarative_comic_page}.dart`
- C 线：`lib/comic_source/js_source/{models,runtime_ops,comic_source}.dart`、`lib/pages/online_comic/js_comic_page.dart`
- 参考（只读）：`D:\Flutter_Projucts\github\venera\lib\pages\comic_details_page\{comic_page,thumbnails}.dart`、`lib/foundation/comic_source/{models,parser}.dart`
## 7. 修正：预览区改为「手动翻页」（2026-12-11 用户裁决）

### 7.1 问题：三个调用点形态全部错位

B 线把预览改成了 `SliverGrid` 连续滚动，并引入 box / sliver 双形态；但基类
`BaseOnlineComicPage` 是把各区块**拼进 `Column`** 的（`base_online_comic_page.dart:762-767`
的 `afterDescription` 插槽就是一个 box 插槽）。于是三个调用点全部非法：

| 调用点 | 写的形态 | 插槽要求 | 结果 |
|---|---|---|---|
| `eh_comic_page_v2.dart:265` | `SliverToBoxAdapter(child: BoundedComicPreview(...))` | box | box 里放 RenderSliver → 断言 |
| `js_comic_page.dart:286` | `BoundedComicPreview.sliver(...)` 直接返回 | box | 同上 |
| `declarative_comic_page.dart:181` | `CustomScrollView(slivers: [BoundedComicPreview(...)])` | sliver | slivers 里放 box → 断言 |

「与详情页连续滚动」在这个架构下做不到，除非把基类渲染结构从 `Column` 改成
`CustomScrollView`——那会影响**所有源**的详情页，风险和工量都远超本主题。

### 7.2 方案：手动翻页（用户指定）

用户裁决：**不要连续滚动，改成分页浏览——可左右拖动翻页，同时保留翻页按钮。**

- 预览区变成 `PageView`（横向），**一页一屏网格**；
- 左右**滑动**翻页（`PageView` 自带手势）；
- **底部保留上一页/下一页按钮**（无障碍与精确操作；滑动之外的第二条路径）；
- 页码指示「第 x / y 批」；
- 每批仍按 venera 的网格几何渲染（单元最大 200、比例 0.68、圆角 8 + outline、图下页码）。

这个形态**天然是 box**：`PageView` 有确定高度、自己管横向滚动，塞进 `Column` 完全合法，
三个调用点统一回到 box 形态即可。

### 7.3 顺带修掉的问题（`final-verify` 子代理查出的）

1. **JS 缩略图点击语义错位**（真 bug）：`onRead: (page) => onRead(context, data, ep: page)`
   把 `ep` 当章节号传，`ComicReadingPage(readingData, initialPage, initialEp)` 的第二参才是
   页码 → 点第 14 张会打开「第 14 章第 1 页」。应仿 EH 的 `readPreviewPage`：
   `ComicReadingPage(readingData, pageNumber, 1)`（首页章节、第 N 页）。
2. **JS 分页回调不可达**：初始 document 没传 `next` → `_next == null` → 组件首行就 return，
   「滚到底续取」永远不触发。改成翻页形态后，这个点变成「翻到最后一页时自动预取下一批」，
   逻辑要重新接线。
3. **`startIndex` 跨批不累计**：每次都传 `data.thumbnails!.length`，第 3 批起页码重复。
   需要「首批长度 + 之前每批源 URL 条数」的累计偏移。注意基类 `build` 每次 notify 都会重跑，
   **累计值不能放局部变量**——要放进有稳定 State 的地方（`PageController` 所在 State 或
   `document.next` 编码）。
4. **`runtime.thumbnails` 返回 null 被静默当「到底了」**：`canPage` 已用 `hasPath` 过滤掉
   「源没实现」，走到 null 基本等于真实失败，应抛错让组件显示重试，而不是空文档。
5. **`declarative_comic_page.dart:189` 在 `build` 里自增 `_documentSerial`**：每次父级重建
   都会换 key、丢 State（滚动监听每帧 notify 时会反复重建）。翻页形态下这个 key 必须稳定。
6. **EH 的 `SliverToBoxAdapter` 包装**：回到 box 形态后要一起去掉。
7. **`test/comic_preview_sprite_test.dart` 2 条既有失败**：它们断言 `[DetailPreview] reason=...`
   诊断日志，但全仓（含 HEAD）都不存在该日志代码，属既有测试与实现脱节。翻页改造后统一把
   断言改为 UI 文案（`预览裁切不可用` / 重试按钮）。
8. **`test/round19_preview_navigation_workflow_test.dart` 14 条失败**：它在找 `下一批/上一批`
   与 `第 14 页` 文案。翻页改造后按钮文案会保留（本轮反而更容易适配），`第 N 页` 改为
   按新实现断言。

### 7.4 验收

- `dart analyze lib` 干净；
- `test/comic_preview_test.dart` 按翻页形态重写：PageView 存在、滑动可翻页、按钮可翻页、
  按钮在首/末页的禁用态、每批网格几何仍符合 venera；
- `test/comic_preview_regression_test.dart` 三条保持绿（box 构建不抛、sliver→box 断言、
  scope 失效提示）；
- 三个调用点回到 box 形态且**运行期不再抛 RenderSliver 断言**；
- `test/round19_preview_navigation_workflow_test.dart` 与 `test/comic_preview_sprite_test.dart`
  适配后全绿；
- JS 预览：点击缩略图打开**第 N 页**而不是第 N 章；翻到末页能续取下一批且页码连续。

## 8. 落地记录：翻页形态与 JS 预览接线（2026-12-11）

### 8.1 组件形态（`lib/components/bounded_comic_preview.dart`）

| 项 | 值 |
|---|---|
| 结构 | 标题 `Preview` → 横向 `PageView`（`itemCount = 页数`）→ 错误行（有错时）→ 底部翻页条 |
| 一页 | `BoundedComicPreview.pageSize = 12` 个单元（4 列 × 3 行）；最后一批可不足 12 |
| 网格 | 每页一个 `GridView.builder`，`SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 200, childAspectRatio: 0.68)`，单元内边距 8 |
| 高度 | `viewportHeight = 520`（标题 + 3 行网格 + 翻页条，1440 桌面窗口放得下） |
| 按钮 | `previousPageLabel = '上一页'` / `nextPageLabel = '下一页'`（首/末页 `onPressed: null`） |
| 页码指示 | `第 x / y 页`（单页且无分页时 `无更多页`；单页有分页时 `第 1 页`；末页预取在途时在指示后加一个小转圈） |
| 预取触发点 | **停在最后一页**（`page == pageCount - 1`）且 `next != null`、未 busy、无错误 → 帧回调里 `_loadMore()`。空页（0 单元）也会触发，保证「只实现 loadThumbnails、首批为空」的源能自己拉首批 |
| 错误态 | `预览加载失败，请重试` + 「重试」按钮；预取失败不再重复发请求（`_error != null` 拦住），重试成功后恢复 |
| 已删除 | `.sliver` 工厂、`sliverOnly` 字段——只剩一种 box 形态 |

### 8.2 JS 预览四个 bug 的修法（`js_comic_page.dart`）

1. **点击语义错位**：新增 `JsComicPage.readPreviewPage(context, data, pageNumber)`
   → `ComicReadingPage(readingData, pageNumber, 1)`（首页章节、第 N 页），
   与 EH / NH 的 `readPreviewPage` 同口径；越界（`page > maxPage`）直接忽略。
2. **分页回调不可达**：`buildSectionAfterDescription` **无条件**给一个
   `JsPreviewCursor(offset: 0).encode(allowEmptyNext: true)` 作 `next`，
   组件据此在「最后一页（哪怕就是空的首屏）」预取首批。
3. **`startIndex` 跨批累计**：累计值编码进 `ComicPreviewDocument.next`
   （`JsPreviewCursor`：`js-preview://cursor?next=<源游标>&offset=<已取条数>`），
   由组件的 State 携带、作为 opaque 游标回传；本页的回调**无状态**，
   每次只解码 → 不受父级 `build` 重跑影响。
4. **`runtime.thumbnails` 返回 null**：`hasPath` 已过滤「源没实现」，因此 null
   只剩「真实失败」一种含义；改为**抛 `StateError`**（保留 warning 日志），
   由组件显示错误 + 重试，不再静默当「到底了」。返回值不是 Map / 没有
   `thumbnails` 数组时同样抛错。
5. **首批缺失**：渲染条件改为 venera 的 `thumbnails != null || 源实现了
   comic.loadThumbnails`；`thumbnails == null` 但源实现了分页时，首批为空，
   由 8.2.2 的起始游标自动拉取。

### 8.3 三个调用点

| 文件 | 最终形态 |
|---|---|
| `eh_comic_page_v2.dart` | 直接返回 `BoundedComicPreview(...)`（去掉 `SliverToBoxAdapter`） |
| `js_comic_page.dart` | 直接返回 `BoundedComicPreview(...)`（去掉 `.sliver`） |
| `declarative_comic_page.dart` | `Column[Dropdown, FutureBuilder → BoundedComicPreview]`（去掉 `CustomScrollView(slivers:)`）；`_documentSerial` 只在 `onChanged` / 重试里自增，`build` 里不再自增 |

### 8.4 测试适配（改了断言的逐条说明见各测试文件注释）

- `comic_preview_test.dart`：解析器用例保留 12 条；widget 用例按翻页形态重写 6 条
  （PageView/几何、滑动翻页、按钮翻页与禁用态、末页预取失败→重试→页码连续、
  空首批自动取、scope 失效不画网格）。
- `comic_preview_regression_test.dart`：3 条保持，第 2 条从「sliver 形态」改为
  「box 放进详情页 box 插槽」。
- `comic_preview_sprite_test.dart`：把断言 `[DetailPreview] reason=...` 诊断日志
  的两处改为 UI 文案（`预览裁切不可用` / 「重试预览」按钮可点）+ 「不应存在诊断日志」。
- `round19_preview_navigation_workflow_test.dart`：14 条流程 + 2 条 EH 用例适配
  （按钮文案、页码断言改为单元 `Semantics` label、`PageView` 预建相邻页导致
  「第 4 格不存在」不再等价「不在第 2 页」→ 改断言翻页指示器）。
- **新增** `comic_preview_callsites_test.dart`：EH / JS 两个调用点各自把
  `buildSectionAfterDescription` 的返回值放进**详情页真插槽**（`CustomScrollView`
  → `SliverList` → `Column`），断言 `takeException()` 为 null、`PageView` 在、
  无 `SliverToBoxAdapter`。把 EH 调用点临时改回 `SliverToBoxAdapter` 实测该用例
  会报 `A RenderFlex expected a child of type RenderBox but received a child of
  type RenderSliverToBoxAdapter` —— 用例确实能抓住这个回归。
- `comic_preview_layout_test.dart`（未跟踪的既有测试）：同步到翻页形态——
  「滚到底懒加载」改为「末页自动预取」，「第 N 页」单元文案断言改为数字 +
  `Semantics` label，点单元改用热区中心。


## 9. 没有预览数据时整块隐藏（2026-12-11 用户反馈）

**问题**：用户真机打开一个**声明式源**（H-Comic）的作品详情页，底部出现一块空白：

```
                     Preview          ← 居中标题
                        (约 520 高空白)
暂无逐页预览                         ← 左对齐小字
```

这个源根本没有逐页预览，却渲染了标题 + 固定 520 高的空页 + 占位文案。用户要求：
「**没有预览的时候不用显示的**」。

**根因**：§7 为了支持「只实现 `comic.loadThumbnails`、`loadInfo` 不给 `thumbnails`」的源
（如 ehentai.js），把渲染条件放宽成「有首批 **或** 源实现了分页」。但声明式源这条路上
`loadDocumentWithAbort` 可能被传了却出不了数据，于是空页照画；外加 `_gridPage` 在
`count == 0` 时返回占位文案、外层固定 `viewportHeight = 520`，空态就撑成一整块空白。

**方案**：新增同步判据 `_hasNoPreview`，在 `build` 里早退成 `SizedBox.shrink()`：

```dart
bool get _canPrefetch => _next != null && widget.loadDocumentWithAbort != null;
bool get _hasNoPreview => _entries.isEmpty && !_canPrefetch && _error == null;
```

只看当前 State（`_entries` / `_next` / `_error`），**不做异步判断**；返回零尺寸而不是
`null`（组件返回类型是 `Widget`，调用点直接 `return BoundedComicPreview(...)`）。
`_gridPage` 空页改为返回 `SizedBox.shrink()`，**删掉「暂无逐页预览」占位文案**——
有错误时由 `_errorRow` 统一显示错误 + 重试，不会重复两遍。

三种情况**必须继续渲染**（不能误伤）：

| 状态 | 行为 |
|---|---|
| entries 空 + `next == null`（或没有 loader）+ 无 error | 整块隐藏 |
| entries 空 + `next != null` + 有 loader | 照常渲染并在首帧预取（**不先隐藏再出现**，避免闪烁） |
| `error != null` | 照常渲染错误 + 重试 |
| entries 非空 | 照常翻页 |
| 预取回空且 `next` 变 null | `setState` 后随判据变成隐藏 |

**验收**：

- `dart analyze lib` → **No issues found!**
- `test/comic_preview_regression_test.dart` 从 3 例扩到 **8 例**（新增 5 例）：空 + 无 next + 无 error → 整块不渲染（标题/PageView 均 findsNothing、渲染盒面积 0）；空 + 无 next 但给了分页回调也不渲染（不发请求）；空 + 有 next → 仍渲染且高度 > 0；有 error → 仍渲染错误与重试且点击可恢复；预取回空且到底 → 变为隐藏。
- 回归：`comic_preview_test`（18）+ `comic_preview_regression`（8）+ `comic_preview_callsites`（3）+ `comic_preview_sprite`（3）+ `comic_preview_read_route`（1）合计 **33 例全绿**；`round19_preview_navigation_workflow` **17 例全绿**。
- **真机待验**：声明式源（H-Comic）详情页不再出现预览空白块；JS 源（ehentai.js 这类只实现 `loadThumbnails` 的）预览区仍能正常出现并翻页。

## 10. 一页 = 一屏（3 列 × 3 行）+ 按 venera 源码对齐视觉（2026-12-12）

### 10.1 问题：一页 12 个，但一屏只放得下 4 个

用户真机反馈：预览区手机上只有 **2 列 × 2 行 = 4 个**，下面立刻是翻页条，与「一页 12 个」的设定矛盾。

根因是三个固定值互斥：

| 参数 | 当时值 | 手机上（可用宽约 374dp）的实际效果 |
|---|---|---|
| `maxCrossAxisExtent` | 200 | `ceil(374/200)` = **2 列** |
| `childAspectRatio` | 0.68 | 每格宽 187 → 高 275 |
| `viewportHeight` | 固定 520 | 只装得下 **2 行** |
| `pageSize` | 固定 12 | 一页 12 个，但只显示 4 个 |

### 10.2 方案：pageSize 由布局算出

新增纯计算类 `ComicPreviewLayout`，列数用与 `SliverGridDelegateWithMaxCrossAxisExtent`
**完全相同**的公式：

```
usable    = max(0, 可用宽 - gridPadding.horizontal)
columns   = max(1, ceil(usable / 130))
cellWidth = usable / columns
cellHeight= cellWidth / 0.68
pageSize  = columns × pageRows(3)
gridHeight= cellHeight × 3
```

- `maxCrossAxisExtent: 200 → 130` → 手机 `ceil(374/130)` = **3 列**，一页 **9 个**
- 删掉固定 `viewportHeight`，高度按 3 行实际高度自适应 → **一页刚好填满，页内不滚动**（`NeverScrollableScrollPhysics`）
- `GridView` 高度恰为 3 行，整块高 ≈ 650dp（390 屏）/ ≈603dp（真实详情页可用宽 358）
- 宽屏自然多列（1200 宽 → 10 列、一页 30 个），不写死列数
- 0/负/无界宽度退化为空布局（不把 `Inf` 喂给 `ceil`）

**`_page` 夹紧**：旋转/分屏导致列数变化时 `_pageCount` 会变小。当帧把 `_page` 置为
`pages - 1`（避免翻页条出现「第 7 / 3 页」），`PageController` 不能在布局中改位置 →
帧后 `jumpToPage(pages - 1)`，否则停在空白页。

**顺带修的真 bug**：预取触发点原来只看「被构建的页 == 最后一页」，而 `PageView`
在 `itemCount` 1→2 时会顺手构建相邻页 → 实测提前多取一批。现在要求
`page == _page`（当前页）且为最后一页。

### 10.3 视觉按 venera **源码**对齐

用户发来 venera 截图要求「就像它这样」。**先按截图猜参数是错的**，改为直接读
`D:\Flutter_Projucts\github\venera\lib\pages\comic_details_page\thumbnails.dart`：

| 项 | venera 源码 | 本仓落地 |
|---|---|---|
| 标题 | `ListTile(title: Text("Preview".tl))`（`.tl` 查 `translation.json` → 简体「预览」） | `ListTile(title: Text('预览'))`（左对齐、16dp 行内边距、`bodyLarge`） |
| 图片填充 | `AnimatedImage(fit: BoxFit.contain)` | **`BoxFit.contain`**（截图看着「满」是因为缩略图本身比例接近格子） |
| 页码 | `Text((index + 1).toString())`，**无 style** | `Text('${entry.pageNumber}')`，默认 `bodyMedium` |
| 边框 | `Border.all(color: colorScheme.outline)`，圆角 8 | 同（实色，不是 `outlineVariant`） |
| 单元内边距 | `context.width < changePoint(600) ? all(4) : all(8)` | 同（本仓复用 `lib/foundation/def.dart` 的 600） |
| 网格 | `maxCrossAxisExtent: 200` + `childAspectRatio: 0.68` | 比例保持 0.68；`maxCrossAxisExtent` 用 130（用户要 3 列，**有意偏离 venera**） |
| 翻页条 | venera 无（它连续滚动） | **保留**（用户明确要求左右翻页） |

**教训**：截图上看到的「大号页码」「填满」「淡边框」全是误读——源码里页码无 style、
图是 contain、边框是实色 `outline`。有源码就只读源码。

**scope 失效提示**（`_notice`）也改用同一个 `ListTile` 标题，避免切换来源/账号时
区块标题风格与高度跳变。

### 10.4 验收

- `dart analyze lib` → **No issues found!**
- `comic_preview_test` **22 例** / `comic_preview_regression` **8** / `comic_preview_callsites` **3** / `comic_preview_sprite` **3** / `comic_preview_read_route` **1** / `comic_preview_layout` **4** → 合计 **41 例全绿**
- `round19_preview_navigation_workflow` **17 例全绿**
- 新增覆盖：布局算法单测（374→3 列/9 个、600→5/15、1200→10/30、100→1、0/∞/−10 退化）；手机 3 列×3 行=9（按单元 `Semantics` 左上角分组验证）、第 10 格不构建、页内 `maxScrollExtent < 0.5`、`PageView` 高 == 3 行高；320 窄屏不溢出；变宽后 `_page` 自动夹紧；标题 `预览` 且被 `ListTile` 包裹（left=16、`bodyLarge`）；页码 `style == null`；边框 `outline` 实色；手机单元内边距 4dp；contain 像素测试（横图不裁切、上下透明留白、等比不拉伸）。
- **顺带修复**：`test/comic_preview_layout_test.dart` 里过期的 `maxCrossAxisExtent == 200` 断言（改 130）与文件头「一页 = 一批 12 个单元」描述。

### 10.5 真机待验

1. 3 列约 114dp 格宽下缩略图是否够辨识（用户明确要 3 列，这是最需要肉眼确认的点）
2. `ListTile` 标题比原实现高 12dp（56 vs 44），预览区整体下移后与 venera 的留白是否一致
3. `outline` 实色边框在浅色/深色主题下的可见度
4. 320dp 窄屏 / 1.6× 字号下无溢出
5. 360dp 级手机上可用宽约 312 → 翻页条会退化为纯文字（`compactPagerWidth = 340` 阈值），确认可接受

## 11. JS 详情从历史重开时的作品标识与诊断（2026-12-13）

- 问题：绅士漫畫错误页的作品字段带有本地 `js:custom_js_wnacg:` 包装。历史重开会把整串交给 `comic.loadInfo`，源用它拼详情路径。旧日志另记一次网络不可达和三次标题选择器未命中，不能据此认定登录失效。
- 方案：区分持久化 target、站点作品 ID 与下载记录 ID。重开时按来源还原站点 ID，详情入口保护旧数据，保持本地记录不变。复核异常分类及可复制诊断的脱敏。
- 验收：用 `412639` 复现历史重开并检查传给源的真实参数、同源下载匹配、预览及阅读身份。覆盖普通 ID、带冒号和 URL 的 ID、跨源与异常输入，并执行相关回归及静态检查。真机结果单独记录。

修复前离线复现了包装后的 ID 进入 `comic.loadInfo`；修复后详情、重试与预览只传裸 ID，同源下载按原哈希匹配，旧历史及收藏键不变。解析失败不再提示重新登录，脚本异常进入诊断前先脱敏。相关九组离线回归 336 例通过，未进行站点真机复验。

## 12. EH 内置源预览恢复与通用预览贴边（2026-12-15）

- 问题：EH 内置源详情页所有预览格显示「预览裁切不可用」。抓取真实 EH 画廊页确认当前雪碧图内联样式为 `background:transparent url(...) -200px 0 no-repeat`（纵向偏移 `0` 不带 `px`），旧解析正则要求两个偏移都带 `px`，导致裁切几何解析失败；同一雪碧图被多个页面共用，于是全部被判为无法裁切。另通用 `BoundedComicPreview` 位于基类 16dp 内边距内再叠网格 8dp 与单元 4dp，左右比 venera 多出约 24dp，卡片偏小。
- 方案：EH 预览解析接受带/不带 `px` 的偏移（含 `-0px 0` 与 `background-position` 声明）并补真实 markup 回归；基类增加「简介后区块贴满屏幕宽度」可选能力，仅 EH / JS / NH 的预览启用，网格左右 padding 改为 0、单元 4dp 保持不变，标题仍按 ListTile 16dp 对齐；不改变点击页号、分页游标和裁切防错。EH 内置源走画廊 HTML（非官方 API）。
- 验收：用真实 EH 63 页画廊 HTML 验证解析出 20 条带裁切条目、下一页游标为 `?p=1`；新增 `-200px 0` 真实格式、跨页雪碧图、无几何拒绝用例；验证手机上预览区左右边距为 4dp、标题仍 16dp、3 列不变，相关回归与静态检查通过；真机出图另记。

验证回写（2026-12-15）：抓取真实 EH 画廊 `4406393` 三份文档（63 页 / 每页 20 格）：修复前 20 条全部 `sharedSheet=true`、`thumbnail=null`；修复后三页分别解析出 20/20/3 条，全部带裁切，第一格与最后一格的 x 偏移分别为 0/3800（首尾两页）与 0/400（末页 3 条），游标依次为 `?p=1` / `?p=2` / `null`。真实页面中的雪碧图为 `4000×300`，单格 `197×300`、列距 `200px`，裁切坐标在有效范围内。`dart analyze lib` 0 问题；预览与导航回归 63 例（含 411/432 手机固定 3 列新增用例）、其它详情页回归 75 例通过；声明式工作流用例因 Windows 临时目录占用在 tearDownAll 删除失败，与本次改动无关。真机图片渲染与左右观感仍待验证。

追加（2026-12-15 晚，真机截图）：贴边后部分手机可用宽 >390dp，旧公式 `ceil(宽 / 130)` 从 3 列变成 4 列（截图为 4 列 × 3 行）。方案：`ComicPreviewLayout` 在 `< changePoint(600)` 的手机宽度下把列数封顶 3；格宽仍由布局计算，`GridView` 改用与布局一致的定列数 delegate。验收：390 / 393 / 411 / 432 宽均 3 列，320 仍 3 列，600 / 1200 保持 5 / 10 列；贴边 4dp、标题 16dp 不变。已运行：`comic_preview_test` 24 + `comic_preview_layout_test` 4 + `comic_preview_full_bleed_test` 3 + 其余预览/导航 32 = **63 例通过**，`dart analyze lib` 0 问题；411/432 宽贴边后 3 列、卡片距屏幕 4dp 已由 widget 测试锁定。

登录补充：第二次提示的 7 条是当前 WebView 快照里经按名称去重及格式检查后提交的 Cookie 数量，不能认定其中有有效会话。通用网页登录与粘贴入口共用写入函数；旧日志中的「粘贴」并不能区分入口。首页探测不验证账号，提示和日志已按这个边界更正。
