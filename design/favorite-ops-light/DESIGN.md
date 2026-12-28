# 收藏操作界面 · 浅色设计稿（favorite-ops-light）

状态：基座完成（屏 1 已交，其余 12 屏由后续写手按 `BRIEF.md` 续写）
创建时间：2026-11-14
产品：PicaKeep（Flutter / Material 3）
画幅：App · 390×844
设计纲要：[BRIEF.md](BRIEF.md)（13 屏共用，先读它再读这份）
配套调研：[04-调研-收藏操作界面现状](../../docs/调研/04-调研-收藏操作界面现状.md)

---

## 1. 这套稿子是干什么的

一句话：**让收藏操作界面具备分组感知，同时统一术语、修掉现状别扭之处。**

调研结论（见调研文档 §0）：收藏页已经是「分组 → 收藏夹」两级，但所有收藏操作入口
（在线漫画收藏面板的本地页签、本地收藏对话框、夹内「复制到」、下载页批量添加）都只读
`LocalFavoritesManager.folderNames` 这个扁平夹名列表，新建夹一路落默认组；同一产品里两套
数据源，界面却只画得出一维。

所以这套 13 屏在设计上落四件事：

1. **分组可见** —— 收藏面板 / 收藏对话框里的收藏夹按分组分区，组名和夹数一眼可读。
2. **归属明确** —— 新建收藏夹时写出「将建在 **默认** 分组」；从某分组里新建默认落该组。
3. **术语统一** —— 组 = 分组，夹 = 收藏夹；不再出现「文件夹」当夹、「夹」当组。
4. **主操作清晰** —— 面板 / 对话框底部永远只有一个主按钮。

保留现状里做对的部分：网络 / 本地双页签、勾选即生效、面板可拖拽、按钮文案随 diff 变化。

与现状（`build/favorite-group-ui-preview/preview-A-current.png`）的差别集中在一处：
**扁平夹名列表 → 按分组分区的收藏夹列表**，其余结构（双页签、底部单一主按钮、
面板高度可拖拽）都沿用。

---

## 2. 主色取自应用自己的主题（重要）

本套稿子的主色**不是自造品牌色**，而是应用默认蓝色主题的 M3 语义色：

```dart
// 应用本身用 ColorScheme.fromSeed，并且支持 Android 动态取色（跟随壁纸）
ColorScheme.fromSeed(seedColor: Colors.blue).light
// → primary = #36618e, surface = #f8f9ff（Flutter 3.41.6 实测）
```

`tokens.css` 里每个颜色都按 M3 角色命名（`--color-primary` / `--color-surface` /
`--color-outline`…），落回 lib 时能一对一映射到 `ColorScheme`：

| 本稿变量 | M3 角色 | 落代码 |
| --- | --- | --- |
| `--color-surface` | surface | `colorScheme.surface` |
| `--color-surface-lowest` | surfaceContainerLowest | `colorScheme.surfaceContainerLowest` |
| `--color-primary` | primary | `colorScheme.primary` |
| `--color-primary-soft` | primaryContainer | `colorScheme.primaryContainer` |
| `--color-on-primary-soft` | onPrimaryContainer | `colorScheme.onPrimaryContainer` |
| `--color-line` | outlineVariant | `colorScheme.outlineVariant` |
| `--color-muted` | ≈ outline（见 §7 偏离） | 建议 `colorScheme.outline` |

**换主题（动态取色）时只改 `tokens.css` 一处**，13 屏一起变；页面里没有任何写死色值。
设计稿里不得引入新的品牌色相，也不要写 `oklch()`、渐变（抽象封面的色块除外，见 §5.6）。

---

## 3. 设计语言

### 3.1 颜色规则

- 60 中性 – 30 白 – 10 主色。主色只出现在：**主按钮 / 选中复选框与 radio / 当前页签
  指示器 / 选中行底 / 链接**。危险色（`--color-danger`）只出现在删除类菜单项上。
- 层级靠「表面色 + outlineVariant 描边」拉开，浮层才给阴影，卡片刻意不加阴影。
- 已勾选行 = 整行 `--color-primary-soft`（#d1e4ff）+ 夹名/数量换
  `--color-on-primary-soft`（#194975，在浅主色底上 7.2:1）；未选中行白底。
- `--color-muted` = #666b73，说明文字用它；**不要比它更浅**（白底 / 面板底都要 ≥ 4.5:1）。

### 3.2 字号 / 间距 / 圆角 / 阴影

全部按 BRIEF §3.2 / §3.3：

```
字：11 / 12.5 / 14 / 15 / 17 / 20 / 24，字重 400 / 500 / 600
距：4 / 8 / 12 / 16 / 24 / 32 / 48，全部 4/8 倍数
角：6 / 8 / 12 / 16 / 24 / 28（面板顶）/ 999
影：sm 0 1px 2px / md 0 8px 24px / lg 0 24px 64px（只给浮层）
```

### 3.3 动效

静态稿只留过渡：200ms `cubic-bezier(.2,.8,.2,1)`；`prefers-reduced-motion: reduce`
里全部关掉（tokens.css 与 app.css 都处理了）。

---

## 4. 屏清单（13 屏，全部为「分组栏 + 纯 CSS 交互」版）

| # | 文件 | 内容 | 状态 |
| --- | --- | --- | --- |
| 1 | [panel-local.html](panel-local.html) | 收藏面板 · 本地页签（核心首屏，分组栏 + 可勾选收藏夹 + 常驻新建区） | ✅ |
| 2 | [panel-network.html](panel-network.html) | 收藏面板 · 网络页签（**单源**：当前源的平台收藏夹单选，无平台栏） | ✅ |
| 3 | [panel-login.html](panel-login.html) | 收藏面板 · 网络页签 · 未登录 | ✅ |
| 4 | [panel-empty.html](panel-empty.html) | 收藏面板 · 本地页签 · 还没有收藏夹 | ✅ |
| 5 | [dialog-single.html](dialog-single.html) | 本地收藏对话框 · 单本（分组栏 + 可勾选收藏夹） | ✅ |
| 6 | [dialog-batch.html](dialog-batch.html) | 本地收藏对话框 · 批量（分组栏 + 可勾选收藏夹） | ✅ |
| 7 | [new-folder.html](new-folder.html) | 新建收藏夹对话框（归属明确） | ✅ |
| 8 | [folder-menu.html](folder-menu.html) | 收藏夹 ⋮ 菜单 | ✅ |
| 9 | [group-menu.html](group-menu.html) | 分组管理菜单 | ✅ |
| 10 | [move-picker.html](move-picker.html) | 移动到分组（底部面板） | ✅ |
| 11 | [copy-picker.html](copy-picker.html) | 复制到分组（底部面板） | ✅ |
| 12 | [copy-to.html](copy-to.html) | 夹内容页「复制到收藏夹」（分组栏 + 单选收藏夹） | ✅ |
| 13 | [multi-select.html](multi-select.html) | 收藏页多选栏 | ✅ |

**全部 13 屏的收藏夹 / 平台列表都已升级成「分组栏（横向文字页签 + 下划线）+ 当前组列表」
的纯 CSS 交互版**（2026-11-14 用户反馈后统一升级）：切组、勾选 / 单选都能真点，
不需要 JS。原来用来演示这个方向的两个变体稿（`copy-to-tabs.html` /
`panel-network-tabs.html`）已并入正式屏并删除，画布上不再有重复屏。

屏间导航见 BRIEF §9；13 屏的链接全部可达（`check_design` 实测）。

---

## 4b. 统一后的数据口径（BRIEF §10 是唯一权威）

4 个分组、9 个收藏夹，夹名全局唯一（同一产品里不会有两个同名夹）：

| 分组 | 收藏夹（数量） |
| --- | --- |
| 默认 | 全部收藏 42、单行本 18 |
| 禁漫 | 同人志 7、Cosplay 3 |
| 自建 | Pixiv 插画 126、已下载 9 |
| E-Hentai | 同人 CG 12、画集 8、写真集 5 |

- 收藏页背景顶栏副标题统一「4 个分组 · 9 个收藏夹」（folder-menu / new-folder /
  multi-select / move-picker / copy-picker / group-menu 六屏一致）。
- **4 个收藏操作入口全部能选到任意分组的夹**（BRIEF §1 的底线）：panel-local /
  dialog-single / dialog-batch / copy-to 四屏都改成「分组栏切组 + 当前组列表」，
  4 组 9 个夹全部可达（同人 CG 12 / 画集 8 / 写真集 5 在 E-Hentai 组）；multi-select 同样。
- 平台（网络收藏源）是另一层概念：Picacg / E-Hentai / 禁漫 / Nhentai / Pixiv / Komiic，
  **Pixiv 是平台不是分组**，不要出现在分组列表里。
- **分组栏的使用边界**：分组栏（`.tabbar`，横向文字页签 + 下划线）只用于「**分组 → 收藏夹**」
  这种多组结构——本地页签、两个本地收藏对话框、复制到收藏夹。**网络页签是单源**：
  收藏面板是从某一个源的漫画详情页打开的（比如 Picacg），网络收藏只服务当前这一个平台，
  不存在「跨平台切换」，所以网络页签**不做平台栏**，只列当前源的平台收藏夹
  （2026-11-14 用户纠正：「网络不是这样的，因为人家是单源的，所以网络源的这个不成立分组栏」）。

---

## 5. 基座文件与用法

```
design/favorite-ops-light/
├── BRIEF.md           设计纲要（13 屏共用）
├── DESIGN.md          本文件：设计决策 + 基座用法 + 交接
├── QA-copy.md         文案与术语审查清单（task-8 产出，收尾依据）
├── tokens.css         颜色 / 字号 / 间距 / 圆角 / 阴影 / 动效 / 面板高度 / 疏密 / 边距
├── app.css            全部组件类（BRIEF §7 + 基座补充类，见 §6）
├── icons.svg          35 个 <symbol> 线性图标（BRIEF §8 全部）
├── tweaks.json        4 个真接上的调节滑块
├── 13 屏 HTML         panel-local / panel-network / panel-login / panel-empty /
│                      dialog-single / dialog-batch / new-folder / folder-menu /
│                      group-menu / move-picker / copy-picker / copy-to / multi-select
└── 2 个交互变体       copy-to-tabs.html / panel-network-tabs.html（纯 CSS，只做画布对比）
```

每屏 `<head>` 固定这三行 + `<meta name="dsh-design" content="app">`：

```html
<link rel="stylesheet" href="tokens.css">
<link rel="stylesheet" href="app.css">
<!-- 图标：<svg width="18" height="18"><use href="icons.svg#i-folder"></use></svg> -->
```

### 5.1 手机外壳（每屏一模一样，照抄）

```html
<div class="screen">
  <div class="status-bar">
    <span>9:41</span>
    <span class="status-bar__icons">
      <svg width="17" height="17"><use href="icons.svg#i-signal"></use></svg>
      <svg width="17" height="17"><use href="icons.svg#i-wifi"></use></svg>
      <svg width="24" height="17"><use href="icons.svg#i-battery"></use></svg>
    </span>
  </div>
  <!-- 背景页 + 浮层 -->
  <div class="home-indicator"></div>
</div>
```

`.screen` 是 `min-height: 100vh` 的定位容器（不是写死 844）：工作台按 390×844 显示，
多尺寸视图（375 / 430）下高度跟着视口走，面板高度用 `--sheet-height` 的百分比算。

**浮层定位口径**（2026-11-14 质检轮统一）：

- **对话框 `.dialog`：`position: fixed`**（模态层，相对视口居中）。背景页不滚动，视觉上
  与绝对定位一致；fixed 让体检工具能明确区分「浮层 / 页面内容」，不会把白面对话框后面的
  背景文字误判成叠字。
- **底部面板 `.sheet`、锚定菜单 `.menu`：`position: absolute`**，挂在 `.screen` 里：
  面板贴屏幕底边（高度用 `--sheet-height` 百分比），菜单贴各自的锚点（位置由各屏局部
  `<style>` 给 `top` / `right`）。
- 对话框/菜单/面板都不写 `z-index` 之外的分层 hack：z 序固定为 backdrop 0 < scrim 5 <
  浮层 20 < 状态栏与 home indicator 30。

### 5.2 四种背景页

背景页 = `.backdrop` + 变体类 + 页面部件，最后一定有一层 `.scrim`（`position: absolute;
inset: 0; z-index: 5`，半透明冷黑）。背景页只作场景说明，**不能抢焦点**，里面的返回、
按钮一律用 `<span>` 不用 `<a>`（避免产生假的跳转目标）。

- `.backdrop--detail`：在线漫画详情页（`.topbar` + `.detail`，含 `.detail__cover` 封面 /
  `.detail__title` / `.detail__meta` / `.detail__tags` / `.detail__cta`）。
- `.backdrop--favorites`：收藏页。部件顺序：`.topbar` → `.section`（`.net-list` 6 个网络源
  → `.actions` 5 个操作）→ `.chipbar`（分组胶囊）→ `.folders` >
  `.folders__grid`（`.folder` 双列夹网格）。
- `.backdrop--downloads`：下载页。`.topbar` → `.segmented`（已下载 / 下载中）→
  `.media-list` > `.media-row`（封面 + 两行字）。
- `.backdrop--folder`：夹内容页。`.topbar`（标题「单行本」+ `.topbar__sub` 「18 本 · 默认分组」）
  → `.comic-grid` > `.comic`（`.cover` + `.comic__title`）。

屏 1 的 `--detail` 写法可直接照抄（`panel-local.html` 的 `.backdrop--detail` 段）。

### 5.3 底部面板（分组栏交互版的骨架）

收藏操作面板统一是「页签 / 标题 → **分组栏** → 当前组列表 → 常驻新建区（可无）→ 底部按钮」：

```html
<section class="sheet" role="dialog" aria-modal="false" aria-label="…">
  <div class="sheet__handle"></div>

  <div class="tabs" role="tablist">
    <a class="tab" href="panel-network.html" role="tab" aria-selected="false">网络</a>
    <span class="tab is-active" role="tab" aria-selected="true">
      本地<span class="tab__indicator"></span>
    </span>
  </div>

  <fieldset class="group-switch">
    <input class="ctrl" type="radio" name="…" id="…-default" checked> <!-- 4 个分组 -->
    <div class="tabbar"><div class="tabbar__scroll"><!-- 4 个 label.tabbar__tab --></div></div>
    <p class="notice">…</p>
    <div class="sheet__scroll"><!-- 4 个 .tabpanel，只有选中组 display:block --></div>
    <div class="new-folder">…常驻新建区（不随列表滚动）…</div>
  </fieldset>

  <!-- 带标题的面板（屏 10–12）用 .sheet__head 代替 .tabs + .notice -->

  <div class="sheet__footer">
    <a class="btn btn--primary btn--block" href="panel-local.html">完成</a>
  </div>
</section>
```

高度：`.sheet` 由 `--sheet-height` 或各屏局部覆盖。**屏 1（本地页签，68%）**的内部换算：

```
574 = 把手 20 + 页签 56 + 分组栏 45 + 提示行 28 + 列表区 165 + 新建区（常驻）178 + 底栏 81
```

当前分组最多 3 行（3×44 + 2×4 = 140）≤ 列表区 165，所以**一屏就能看到分组栏 +
当前组列表 + 新建区 + 完成按钮**，不需要滚动（这是用户在 2026-11-14 明确要求的）。
面板内部按 `flex` 布局，`.sheet__scroll` 仍是 `flex: 1 1 auto; min-height: 0; overflow-y: auto`
（拖「疏密」滑块把行高调大时才滚动）。

**屏 10 / 11 / 12** 用 `.sheet__head`（标题 + 说明）+ 底部按钮，内部高度见各屏注释。

**「取消 + 主操作」并排**（屏 10 / 11 / 12 三屏）：底部按钮区里放一层
`.sheet__actions`，取消用 `.btn--text`（固定 88 宽），主操作 `.btn--primary` 吃掉剩余宽度，
两者等高 48：

```html
<div class="sheet__footer">
  <div class="sheet__actions">
    <a class="btn btn--text" href="folder-menu.html">取消</a>
    <a class="btn btn--primary" href="panel-local.html">移动</a>
  </div>
</div>
```

### 5.4 对话框（分组栏交互版的骨架）

宽 342（`calc(100% - 48px)`）、`max-height: 72vh`、圆角 24、白色、`position: fixed`。
收藏对话框的列表区已改成「分组栏 + 当前组」：一次只显示一组（2–3 行），**不再需要
40vh 的滚动区**，对话框高度随内容（约 350–400），4 个分组都能通过切组看到。

```html
<div class="dialog" role="dialog" aria-modal="true" aria-label="添加到本地收藏">
  <h2 class="dialog__title">添加到本地收藏</h2>
  <p class="dialog__sub">チェンソーマン 第 2 部 · 第 1 话</p>

  <fieldset class="dialog__group-switch">
    <input class="ctrl" type="radio" name="single-group" id="single-group-default" checked> <!-- ×4 -->
    <div class="tabbar"><div class="tabbar__scroll"><!-- 4 个 label.tabbar__tab --></div></div>
    <div class="dialog__list"><!-- 4 个 .tabpanel，各一组 .list（隐藏 checkbox + label.folder-row） --></div>
  </fieldset>

  <a class="btn btn--text dialog__new" href="new-folder.html">＋新建收藏夹</a>

  <div class="dialog__footer">
    <a class="btn btn--text" href="panel-local.html">取消</a>
    <button class="btn btn--primary" type="button">添加到所选收藏夹</button>
  </div>
</div>
```

底部按钮右对齐，取消在左、主操作在右，最小高 44（主按钮 `--primary` 是 48）。
对话框内的 tabbar 用 `.dialog .tabbar { padding: 0 }` 对齐对话框内容边；
列表行高沿用基座 44，切组 / 勾选全部是纯 CSS 交互。

### 5.5 菜单

```html
<div class="menu" role="menu">
  <div class="menu__head">收藏夹 <strong>单行本</strong> · 18 本</div>
  <button class="menu__item" type="button">…</button>
  <button class="menu__item" type="button">移动到分组 <span class="menu__hint">3 个分组</span></button>
  <hr class="menu__sep">
  <button class="menu__item menu__item--danger" type="button">删除</button>
  <p class="menu__note">组里的收藏夹会移回默认分组</p>
</div>
```

菜单宽 216、圆角 16、白面、阴影 lg、内边距 6；菜单项 44 高。**位置由各屏自己定**：
在页面局部 `<style>` 里给那个 `.menu` 写 `top` / `left`（或 `right`），锚在对应 ⋮ / tune
图标的右下方，不要写死到屏幕外。

### 5.6 收藏夹行 / 复选框 / 单选 / 空态 / 多选栏

```html
<!-- 复选：已勾选 -->
<button class="folder-row is-checked" type="button" role="checkbox" aria-checked="true">
  <span class="folder-row__box"><svg width="16" height="16"><use href="icons.svg#i-check"></use></svg></span>
  <svg class="folder-row__icon" width="18" height="18"><use href="icons.svg#i-folder"></use></svg>
  <span class="folder-row__name">全部收藏</span>
  <span class="folder-row__count">42</span>
</button>

<!-- 单选（屏 2 / 10 / 11 / 12）：把 box 换成 .radio，选中用 .radio.is-checked 或行上 .is-checked -->
<button class="folder-row is-checked" type="button" role="radio" aria-checked="true">
  <span class="radio"></span>
  <span class="folder-row__main">
    <span class="folder-row__name">我的收藏</span>
    <span class="folder-row__sub">已同步 · 214 本</span>
  </span>
  <span class="folder-row__count">214 本</span>
</button>

<!-- 当前所在项 / 来源项（可读的禁用态，代替旧的 45% 透明）：浅底 + 中性描边 + muted 文字 -->
<div class="folder-row folder-row--current" role="radio" aria-checked="false" aria-disabled="true">
  <span class="radio"></span>
  <span class="folder-row__name">默认</span>
  <span class="badge is-soft">当前</span>
  <span class="folder-row__count">2 个收藏夹</span>
</div>
```

- 复选 20×20 圆角 6、1.5px 描边 `--color-line-strong`、白底；选中填 `--color-primary`
  + 白色粗对勾（`i-check`）。
- radio 20 圆、2px 描边；选中描边主色 + 内部 10 圆点。
- 行高 `--row-h`（默认 44，跟「疏密」滑块联动）；两行结构时自动变高。
- **交互版行（正式屏统一用法）**：隐藏控件 + 紧邻的 `label.folder-row`，选中态由基座的
  `.ctrl:checked + .folder-row` 规则画出来（浅主色底、实心勾选 / 实心 radio、
  on-primary-soft 文字），不需要 JS：

  ```html
  <input class="ctrl" type="checkbox" name="local-default" id="local-default-all" checked>
  <label class="folder-row" for="local-default-all">
    <span class="folder-row__box"><svg width="16" height="16"><use href="icons.svg#i-check"></use></svg></span>
    <svg class="folder-row__icon" width="18" height="18"><use href="icons.svg#i-folder"></use></svg>
    <span class="folder-row__name">全部收藏</span>
    <span class="folder-row__count">42</span>
  </label>
  ```

  单选版把 `.folder-row__box` 换成 `<span class="radio">`；来源 / 当前行再加
  `.folder-row--current` 并把控件写 `disabled`。
- **`.folder-row--current`**：「当前分组 / 来源收藏夹」的可读禁用态。`--color-surface-2`
  浅底 + `--color-outline-variant` 描边 radio + `--color-muted` 文字（4.9:1）+ 右侧
  「当前 / 来源」`.badge.is-soft`。不要再给整行 `.is-disabled`（45% 透明会把文字压到
  ~3.4:1，低于 BRIEF §11 的 4.5:1）。语义仍写 `aria-disabled="true"`。
- 空态：`.empty` > `.empty__icon`（40×40 图标，已是 inline-flex）/ `.empty__title` /
  `.empty__desc` / `.empty__actions`。
- 多选栏：`.selection-bar` > `.selection-bar__count` + `.selection-bar__actions`
  （动作按钮用 `.btn--text`）。它**在流内**，放在分组 chip 行下方（BRIEF 屏 13 的位置），
  不是底部固定栏。
- 多选态的夹卡片：`.folder.is-checked` + 里面放 `<span class="folder__check">✓</span>`
  （左上角主色对勾圆点）。选中卡片里夹名 / 图标 / 数量自动换 `on-primary-soft`、
  数量胶囊自动换白底。
- 收藏页每个夹卡片尾部还有 `.folder__more`（28×28 的 ⋮ 槽位，按下态 `.is-pressed`）。

### 5.7 抽象封面（`.cover` + 8 个色变体）

```html
<div class="detail__cover cover cover--a"><span class="cover__title">葬送の<br>フリーレン</span></div>
<li><a class="comic" href="panel-local.html"><span class="cover cover--d"><span class="cover__title">葬送のフリーレン 1</span></span><span class="comic__title">葬送のフリーレン 1</span></a></li>
```

8 个变体 `--a`…`--h` 的渐变都在 `tokens.css` 里，色板只用 BRIEF §4.2 指定的 8 个色；
每个变体带一个几何装饰（大圆 / 斜线 / 网格 / 圆环 / 斜带 / 三角 / 点阵 / 双圆）。
封面尺寸由容器给（`.detail__cover` 104 宽、`.comic .cover` 撑满列宽、`.media-row__cover`
52 宽），比例统一 `aspect-ratio: 5 / 7`。封面文字用 `--color-on-primary`。

### 5.8 调节滑块（`tweaks.json`）

4 个滑块全部真接上（都改 CSS 变量，工作台拖动时 13 屏一起变）：

| 滑块 | 变量 | 范围 | 默认 | 用在哪 |
| --- | --- | --- | --- | --- |
| 面板高度 | `--sheet-height` | 52–86% | 68% | `.sheet` 的 height |
| 疏密 | `--density` | 0.85–1.2 | 1 | `--row-h`、组头上下留白、组间距 |
| 圆角 | `--radius-md` | 4–20px | 12 | 夹行、按钮、输入框、封面、owner-row |
| 边距 | `--gutter` | 12–28px | 16 | 面板 / 列表 / 顶栏 / 底部的左右边距 |

---

## 6. 基座补充类（超出 BRIEF §7 清单，已统一实现在 app.css）

写各屏时**优先用这些**，别再各写一遍局部样式：

| 类 | 用途 |
| --- | --- |
| `.topbar__heading` | 顶栏标题 + 副标题的竖排容器（`.topbar__title` / `.topbar__sub` 放里面） |
| `.cover__title` | 抽象封面上的封面文字 |
| `.detail__body` | 详情页封面右侧的信息列 |
| `.folder-row__main` / `.folder-row__sub` | 两行式行（名称 + 副文字，屏 2 / 12） |
| `.radio` / `.radio.is-checked` | 单选圆点（放在 `.folder-row` 里） |
| `.owner-row` | 「将建在 **默认** 分组」归属块（浅底 + 右侧「切换」文字按钮，屏 7） |
| `.menu__hint` | 菜单项右侧的补充说明（如「3 个分组」） |
| `.badge.is-soft` | 次级容器色的角标变体 |
| `.section` / `.section__head` / `.section__title` / `.section__count` | 收藏页/下载页的区块标题 |
| `.net-list` / `.net-row` / `.net-row__icon` / `.net-row__label` / `.net-row__chevron` | 收藏页的 6 个网络收藏源（双列） |
| `.actions` / `.action` | 收藏页 5 个操作（新建/搜索/排序/更新信息/档位） |
| `.folders` / `.folders__grid` / `.folder` / `.folder__icon` / `.folder__name` / `.folder__count` | 双列夹网格（`padding-top: 24`、卡片 64 高、右侧 ⋮ 槽位都已进基座） |
| `.folder.is-checked` / `.folder__check` | 多选态的夹卡片（屏 13） |
| `.folder__more` / `.folder__more.is-pressed` | 夹卡片尾部的 ⋮ 槽位与按下态（收藏页每格一个操作入口） |
| `.comic-grid` / `.comic` / `.comic__title` | 夹内容页的双列封面网格 |
| `.media-list` / `.media-row` / `.media-row__cover` / `__main` / `__title` / `__sub` / `__trail` | 下载页的漫画行 |
| `.sheet__actions` | 面板底部「取消（文字）+ 主操作（填充）」并排，等高 48（屏 10 / 11 / 12） |
| `.folder-row--current` | 当前分组 / 来源收藏夹的**可读禁用态**（浅底 + 中性 radio + muted 文字 + 「当前 / 来源」badge） |
| `.icon-btn.is-active` | 图标按钮的按下 / 展开态（分组管理 tune 被点开时） |
| `.tabbar` / `.tabbar__scroll` / `.tabbar__tab` / `.tabbar__indicator` | 可横滑的 M3 文字页签栏（高 44、下划线 40×3、**两端渐隐**）；**只用于「分组 → 收藏夹」的多组结构**（本地页签 / 本地收藏对话框 / 复制到收藏夹），交互版靠 `--tab-ind` 变量 + `#x:checked ~` 驱动，静态场景可用 `.is-active` / `[aria-selected="true"]`。网络页签是单源，**不用**它 |
| `.ctrl` | 视觉隐藏但仍可聚焦的 radio / checkbox（纯 CSS 交互的承载）；配套的 `.ctrl:checked + .folder-row` / `.ctrl:focus-visible + .folder-row` / `.ctrl:disabled + .folder-row` 已内置，正式屏不用再写选中态 |
| `.btn:active` / `.btn--text:active` | 按钮按下态（1px 位移 + 既有变量，不加新色值） |
| `.backdrop .detail__cta` | 背景页里的「开始阅读」自动柔化成浅主色块（不抢浮层焦点） |
| `.is-active` / `.is-checked` / `.is-disabled` | 状态类（选中 / 勾选 / 禁用）；`is-disabled` 只用于真正的不可用控件，**当前 / 来源行用 `.folder-row--current`** |

**自己补局部样式时**：只写布局尺寸（`top` / `gap` / `width` / `grid-template-columns`…）；
颜色、字号、圆角、阴影必须用 `var(--…)`，不要出现十六进制色值和 px 字号。

---

## 7. 与 BRIEF 的偏离点（都记在这，实现时照这个来）

1. **`--color-muted` 比 BRIEF 的 M3 outline 深一档**（#666b73，不是 #73777f）。
   原因：面板底是 `#f8f9ff` 不是纯白，`#73777f` 在上面只有 4.32:1，达不到 BRIEF §11
   「正文对比度 ≥ 4.5:1」。`--color-outline` 仍是 #73777f 原值，只把「文字用的 muted」
   加深；色相不变，视觉上仍是同一套中性冷灰。
2. **底部按钮区下内边距 20px**（BRIEF §4.3 写的是 8px）。
   原因：面板贴屏幕底，home indicator 画在 `bottom: 8px`、高 5，8px 的下内边距会让
   「完成」按钮和横条叠在一起。20px = 按钮底边离屏幕底 20，横条顶边 13，留 7px 净空。
   滚动区按这个值算：574 −（20 把手 + 56 页签 + 28 提示行 + 81 按钮区）= 389。
3. **面板内收藏夹行高 44（BRIEF 只给了对话框行高 48）**。
   44 是 4 的倍数、也是触控下限；6 行 + 3 组头刚好放进 389 的滚动区。对话框里的行
   仍是 48（`.dialog__scroll .folder-row`）。
4. **屏 1 的新建收藏夹区在默认 68% 高度下位于滚动区下方**（BRIEF「滚动区末尾」的必然结果），
   静态截图看不到，滚动 / 拖高滑块可见。不是漏写。
5. **`.sheet__handle` 用 `--color-line-strong`**（BRIEF §4.3 指定），在浅色面板上是一条
   中性灰短条；没有额外加拖拽交互（设计稿不写 JS）。
6. **`.tab` 高度 56、文字 15**：BRIEF 只给了高度 56 和下划线规格，字号按「页签是面板里的
   主文字」取 15。下划线 40×3、距底部 6（文字底边到指示器约 8）。
7. **首页 `--sheet-height` 之外没有第二套「小面板」变量**：屏 2/3/4/10–12 需要 52/56/62/64%
   时，在自己的 `<style>` 里覆盖 `.sheet { height: 62% }` 即可（不影响基座）。

以下 8–15 是 2026-11-14 质检轮（task-7）统一口径时新增的，**以这些为准**：

8. **`.chipbar .chip` 内边距收到 12**（基座默认 16）：390 宽下 4 个分组胶囊必须横排放下，
   收到 12 后加上右端渐隐正好；移动端点击区不受影响（最小高仍是 44）。
9. **当前 / 来源行不再用 `.is-disabled` 的 45% 透明**：那一档文字在浅面板上约 3.4:1，
   低于 4.5:1。统一换成 `.folder-row--current`（`surface-2` 浅底 + 中性描边 radio +
   `muted` 文字 4.9:1 + 「当前 / 来源」badge），语义保留 `aria-disabled="true"`。
10. **panel-network 面板 62% → 52%**：3 个两行式平台收藏夹（两行高 72）只占 244，
    62% 时列表下方空出约 65px。收到 52%（439）后滚动区 254，刚好放下，底部「收藏」不空。
11. **copy-to-tabs 面板 64% → 52%**：分组栏一次只显示当前分组（2–3 行），不再需要
    64% 的高度；52%（439）内部 = 把手 20 + 标题区 60 + 分组栏 45 + 提示行 32 +
    滚动区 201 + 底栏 81，3 行 × 60 刚好放下，列表下方不再留 190px 空白。
12. **背景页里的「开始阅读」柔化成浅主色**（`.backdrop .detail__cta`）：主色实心按钮被
    45% scrim 压过之后仍是整块页面上最亮的色块，会盖过浮层（panel-login 尤其明显）。
    只作用于 `.backdrop` 内，前景页按钮不受影响。
13. **屏 13 多选数量 3 → 2**：BRIEF §6 屏 13 的「已选 3 个收藏夹 / 3 个夹卡片被选中」是
    旧数据（当时 E-Hentai 组被写成 3 个夹全选）。按 BRIEF §10，E-Hentai 组正好 3 个夹，
    全选就没有「未选中」的对比、也读不出多选语义。统一改为「已选 2 个收藏夹」+
    E-Hentai 组 3 张卡（同人 CG 12 / 画集 8 / 写真集 5）里 2 张选中、1 张未选中。
14. **矮屏（375×667）降级**：面板按百分比时 52% 只有 347、56% 只有 373，装不下
    425 / 464 的内容。处理：`.sheet` 用 `min-height` 撑开 + 背景页把「被面板盖住的
    那几段」收起来（pickers 收起 `.section/.actions/.chipbar`，panel-empty 收起
    `.detail`），只留顶栏。这样矮屏不需要滚动，也不会出现「浮层文字与背景文字在
    包围盒上重叠」的误报。390×844 与 430×932 不受影响（media query 只在高度 ≤ 700 生效）。
15. **group-menu 的收藏页背景不画夹网格**：分组管理菜单从 chip 行下方（top 418）整块
    盖住夹网格（450 起），画出来只会与菜单文字几何重叠；背景页只作氛围，按
    「被浮层盖住的内容不画」处理（同 move-picker / copy-picker）。

以下 16–22 是 2026-11-14 QA 收尾轮（task-9）按 `QA-copy.md` + 统筹口径新增的：

16. **4 个收藏操作入口补齐第 4 组 E-Hentai**（BRIEF §1 已明确「所有收藏操作界面都必须
    能选到任意分组的夹」）：panel-local / dialog-single / dialog-batch / copy-to 的列表
    末尾加 E-Hentai 组（同人 CG 12 / 画集 8 / 写真集 5，均未勾选）。列表因此变长：
    panel-local 滚动区内三组 370 → 四组 488（滚动区 389，会滚，新建区在更下方）；
    两个对话框 40vh 列表可滚（行 48）；copy-to 滚动区 379 → 内容 488（可滚）。高度预算
    没有变，只是内容进入滚动区。
17. **picker 说明按入口通用化**：move-picker「把选中的收藏夹移到目标分组」、
    copy-picker「把选中的收藏夹复制到目标分组」。两个入口（folder-menu 单夹 /
    multi-select 多夹）共用一屏，说明里不再写死「单行本」「另一个分组」。
    copy-picker 的「默认」行允许选、右侧标「当前」badge（复制回当前组合法）。
18. **重名规则按数据层写全**：new-folder 的说明改成「收藏夹名不能与其它收藏夹重名」
    （夹名跨组全局唯一，调研 §3；旧文案「同一分组内」会让人以为换组可同名）。
19. **示例名不再与真实夹名冲突**：panel-local / panel-empty / new-folder 的 placeholder
    统一「例如：2024 冬 新刊」（旧「例如：单行本」正是默认组已有夹名，会被重名规则拒）。
20. **panel-empty 补归属行**：输入框下加与 panel-local 完全一致的「将建在 默认 分组」；
    空态提示行改「新建收藏夹后会自动勾选」（空库没有夹可勾，「勾选收藏夹后点完成」空转）。
21. **panel-network 的三项都是 Picacg 平台收藏夹**：删掉「本地备份（仅本地可见）」
    （它不属于平台侧，语义自相矛盾），改为「我的收藏 214 / 稍后再看 12 / 未分类 36」；
    `panel-network-tabs` 的 Picacg 段同步。
22. **术语与细节**：folder-menu 的 hint「3 个分组」→「3 个可选」（除当前组外的目标数，
    避免与顶栏「4 个分组」读成矛盾）；对话框 `aria-modal="true"` 统一（new-folder 原为
    false）；multi-select 的夹卡片补 `role="checkbox"` + `aria-checked`；panel-network-tabs
    的「平台分组栏」统一叫「平台页签栏」（平台的「平台」与收藏夹的「分组」不混用）、
    Pixiv 段「收藏夹」改「我的收藏」、数量「1 个」改「1 本」；面板 62% → 54%。
23. **`.ctrl` 抽进基座**：两个交互变体（copy-to-tabs / panel-network-tabs）原先各写一份
    「视觉隐藏但仍可聚焦的 radio」，统一成 app.css 的 `.ctrl` 通用类，两屏删局部重复；
    `.tabbar__scroll` 的渐隐从右端改成两端（滚过之后左端不硬切）。

以下 24 是 2026-11-14 用户反馈后（task-12）的**分组栏交互版升级**，它覆盖前面部分条款
里与面板高度 / 滚动结构相关的描述，以本条为准：

24. **全部正式屏统一升级为「分组栏 + 纯 CSS 交互」版**（用户：「怎么还是之前旧的样式，
    没有我要的那种探索分组栏」）。两个原本只做演示的变体已并入正式屏并删除：
    - **panel-local**：面板页签「本地」下 → 分组栏（默认 / 禁漫 / 自建 / E-Hentai，
      横向文字 tab + 下划线，radio 切换）→ 当前组收藏夹复选框（点行勾选 / 取消）→
      **新建区常驻**（分隔线 + 输入框 + 「将建在 N 分组」+「新建并选中」，归属行随当前
      分组变：从哪个分组新建就落哪个组）→ 底部「完成」。面板 68%（574），内部 =
      把手 20 + 页签 56 + 分组栏 45 + 提示行 28 + 列表区 165 + 新建区 178 + 底栏 81；
      当前组最多 3 行（140）放得进列表区，**一屏即见分组栏 + 列表 + 新建区 + 完成**
      （推翻了 §7-2 / §7-4 / §7-16 里「新建区在滚动区下方、要滚动才见」的旧结构）。
    - **panel-network（已按 task-13 用户纠正改为单源）**：面板页签「网络」下**不设平台栏**
      ——收藏面板是从某一个源的漫画详情页打开的，网络收藏只服务当前这一个平台；
      页签下是说明行「Picacg 的平台收藏夹」+ 该源平台收藏夹 radio 列表
      （我的收藏 214 本 / 稍后再看 12 本 / 未分类 36 本）；面板 **52%**。「收藏」→ panel-local。
      详见 §7-25。
    - **dialog-single / dialog-batch**：对话框内是「分组栏（4 组）+ 当前组复选框」，
      一次只显示一组（2–3 行），**不再需要 40vh 滚动区**，对话框高度随内容（约 350–400）；
      行高回到基座 44（覆盖 §7-3 后半与 §7-16 的「对话框 40vh 列表可滚、行 48」）。
      dialog-batch 初始停在禁漫组（同人志已勾），自建组的 Pixiv 插画也预勾选。
    - **copy-to**：面板里是「分组栏（4 组）+ 当前组 radio」，当前选中「禁漫 / 同人志」；
      默认组的「单行本」是来源行（disabled + `.folder-row--current` + 「来源」badge）；
      面板 64% → **52%**（覆盖 §7-11）。
    - **交互实现**（纯 CSS，无 JS）：4 个隐藏 `.ctrl` radio 做分组切换，
      `#x:checked ~ .tabbar …` 切页签选中态、`#x:checked ~ .sheet__scroll .tabpanel--x`
      切列表显隐；收藏夹行是「隐藏 checkbox/radio + 紧邻 `label.folder-row`」，
      选中态由基座 `.ctrl:checked + .folder-row` 画出来。键盘 Tab 可聚焦、焦点环画在
      label 上。`.tabbar` / `.ctrl` 都是基座公共类，各屏只写「谁被选中」的选择器链和尺寸。
    - 屏间链接全部保留：网络 / 本地页签互链、完成 → panel-local、新建 → new-folder、
      复制 → panel-local 等。

以下 25 是同日用户对上面升级的**设计纠正**，优先级最高：

25. **网络页签是单源，不做平台分组栏**。用户原话：「网络不是这样的，因为人家是单源的，
    所以网络源的这个不成立分组栏」——收藏面板是从某一个源的漫画详情页打开的，它只服务
    当前这一个平台（单源），不存在「跨平台切换」；平台收藏夹只属于当前源。
    所以 `panel-network.html` 删掉了平台页签栏与 6 个平台的切换结构，恢复
    「页签 → 说明行 → 当前源的平台收藏夹 radio 单选 → 收藏」的单源形态（面板 52%），
    行可点选中的纯 CSS 交互保留。
    **边界**：分组栏（`.tabbar`）只用于「分组 → 收藏夹」的多组结构——本地页签、
    两个本地收藏对话框、复制到收藏夹；网络页签不要加平台栏。
    （§7-24 里「panel-network 用平台页签栏」的描述已被本条覆盖。）

---

## 8. 给后续写手的注意点

1. **只写自己的 HTML**，不改 `tokens.css` / `app.css` / `icons.svg` / 别人的屏。
   发现基座缺组件：在自己文件的 `<style>` 里补，并在交稿说明里提「建议基座补 xxx」。
2. **一屏一个文件**，文件名用 BRIEF §6 给的名字（`panel-network.html` 等），
   `<title>` = 「屏名 · PicaKeep」，`<meta name="dsh-design" content="app">`。
3. **状态栏 / home indicator / 外壳**每屏照抄 §5.1，不要改尺寸。
4. **背景页必须压暗**：`.scrim` 不能省；背景里的按钮用 `<span>`，不要造无意义的链接。
5. **链接必须指向 13 屏之一**（BRIEF §9）；返回写具体屏，不用 `history.back()`。
6. **一个主按钮**：面板 / 对话框底部只有一个 `.btn--primary`，其余动作用 `.btn--text`
   或 `.menu__item`。屏 3（未登录）底部不出现主按钮。
7. **文案照 BRIEF §5 / §10**：分组 / 收藏夹术语、中文与数字之间加空格、全角标点；
   不写「示例」「Lorem」这类占位文字。
8. **不用 JS、不用 `on…` 事件属性、不引外网字体 / 图片 / `@import`、不用 emoji 当图标**。
9. 交稿前调 `check_design` 自查（文字截断 / 对比度 / 固定栏压内容 / 死链），
   有想不通的地方按 BRIEF 与调研文档判断，不引入新的设计方向。

---

## 9. 已知限制 / 待办

- **13 屏的链接全部可达**，`check_design` 不报死链。
- `tweaks.json` 的 4 个滑块只在页面上改 CSS 变量，满意后要写回 `tokens.css` 的默认值
  （工作台会提示，或人工同步 `value` 与 `:root` 默认值保持一致）。
- 抽象的 `.cover` 用 `aspect-ratio`，工作台的无头浏览器支持；若将来要在老内核里看，
  需要给每个用完 `.cover` 的容器补 `height` 兜底。
- 本套设计稿是静态交互稿：面板拖拽不写 JS，但**切分组 / 切平台 / 勾选 / 单选是纯 CSS
  可点的**，用隐藏 radio / checkbox + `:checked ~` 驱动；落回 lib 时对应
  `TabBar(isScrollable: true)` + `CheckboxListTile` / `RadioListTile` 等真实控件。
- **设计稿闭环链接与真实返回语义有差距**（BRIEF §9 指定，不为它改 HTML，登记在此）：
  `dialog-single` / `dialog-batch` 的「取消」回 `panel-local`（真实应关闭对话框回详情 /
  下载页）；`copy-to` 的「取消」回 `panel-local`（真实应回夹内容页）；picker 的「取消」回
  `folder-menu`（从多选进入时应回多选态）；`group-menu` 的「分组排序」回 `panel-local`
  （真实应打开排序页）；`folder-menu` 的「重命名」/ `group-menu` 的「新建分组」复用
  `new-folder`（真实是同一个命名对话框的不同 mode）；两个面板的「收藏」回 `panel-local`
  （设计稿闭环，真实是提交收藏并关闭）。
- **`new-folder.html` 只画了命名对话框的「新建收藏夹」一态**：调研 2.3 有 4 个调用点
  （新建分组 / 重命名分组 / 重命名默认组 / 重命名收藏夹 / 新建收藏夹），`title` /
  `nameLabel` / `confirmLabel` 不同；本套用一屏代表，其余态在真实实现里参数化，不另出屏。
- **两个对话框没有 inline 新建**：真实对话框是「新收藏夹名称」输入框 +「新建并选中」就地
  完成（调研 2.2），设计稿按 BRIEF §9 用「新建收藏夹 → new-folder」的跳屏表达，属简化。
- **与 BRIEF 当前文本的两处口径差**（按统筹口径执行，BRIEF 未同步这两处）：
  ① BRIEF 屏 2 仍写「本地备份 / 仅本地可见」，HTML 已按「未分类 / 已同步 · 36 本」；
  ② BRIEF 屏 1 / 屏 7 的 placeholder 仍写「例如：单行本」，HTML 已统一
  「例如：2024 冬 新刊」。其余屏（E-Hentai 4 组、屏 13 已选 2 个）BRIEF 已同步。

---

## 10. 质检与统一记录（task-7，2026-11-14）

**量 → 看 → 改 共 3 轮，最终 `check_design` 14 屏 × 3 种尺寸（390×844 / 375×667 /
430×932）全部通过，0 问题；`look_design` 逐屏看过观感。**

本轮改的东西（除已写进 §6 / §7 的基座回填与偏离外）：

| 文件 | 改动 |
| --- | --- |
| `tokens.css` | 未改（颜色 / 字号 / 圆角都不需要动，全部沿用基座变量） |
| `app.css` | 回填 `.sheet__actions`、`.folder-row--current`、`.folder__more`、`.icon-btn.is-active`、`.empty__icon{display:inline-flex}`、`.folder-row.is-checked .folder-row__sub`、`.folder-row__sub` 等宽数字、`.chipbar .chip` 紧凑内边距、`.tabbar*` 分组栏、`.btn:active`、`.folders`/`.folders__grid .folder`/`.folder.is-checked` 收藏页口径、`.backdrop .detail__cta` 柔化；`.dialog` 改 `position: fixed` |
| `panel-network` | 62% → 52%；删掉两行式行的局部副文字颜色（已进基座）；「收藏」按钮改成指向 `panel-local.html` 的真链接 |
| `panel-login` / `panel-empty` | 删掉局部 `.empty__icon`；detail 背景的 CTA 由基座统一柔化；panel-empty 加矮屏 media query |
| `panel-local` | 未改（基座改动对它无回归） |
| `move-picker` / `copy-picker` | 分组数据改为 §10 口径（默认当前 / 禁漫 2 / E-Hentai 3 / 自建 2）；当前行换 `.folder-row--current`；删掉局部 `.sheet__actions`、`.sheet__sub strong`、`.is-disabled` 覆盖；加矮屏 media query |
| `copy-to` | 来源行换 `.folder-row--current`；删局部 `.sheet__actions` / `.is-disabled` 覆盖 / 说明行强词 |
| `copy-to-tabs` | 面板 64% → 52%；`.tabbar*` 抽到基座（本屏只留 `#group-*:checked` 交互链）；来源行加 `.folder-row--current`；E-Hentai 组补「写真集 5」（3 个夹） |
| `multi-select` | 数据改为同人 CG 12 / 画集 8 / 写真集 5；多选数 3 → 2（留 1 张未选中）；删掉已回填局部的重复样式 |
| `group-menu` | 背景换成多数版（顶栏副标题、网络区块头、网络图标 18、操作第 5 项「档位」、chip 无计数、tune 按下态）；菜单锚点按新结构重算 top 418；被盖住的夹网格不画；当前分组保留「禁漫」、删除分组保留可见 |
| `dialog-single` / `dialog-batch` / `new-folder` | 删掉局部 `.dialog { position: fixed }` 覆盖（基座统一） |

**交给 task-9（按 `QA-copy.md` 收尾修文案）的注意点**：

1. 只改文案 / 结构，别动本轮加的三处布局机制：`panel-empty` 的 `@media (max-height: 700px)`
   块、`move-picker`/`copy-picker` 的矮屏 media query、以及各屏的 `.sheet { height: … }`。
2. 收藏夹名 / 数量 / 所属分组一律按 §4b 的表；E-Hentai 组是「同人 CG 12 / 画集 8 /
   写真集 5」，不要再出现「单行本 5」（单行本属于默认组，夹名全局唯一）。
3. 分组列表里不出现 Pixiv（它是平台，不是分组）。
4. 改完回调 `check_design` 全量（14 屏）确认没有新引入的截断 / 溢出 / 对比度问题。

---

## 11. 文案审查收尾记录（task-9，2026-11-14）

依据：`QA-copy.md`（1 阻断 / 15 重要 / 45 建议）+ 统筹方给定的 10 条处理口径。
原则：修阻断 + 重要 + 值得做的建议；不改 BRIEF；不动 §7 里 task-7 建立的布局机制。

### 11.1 已处理（按 QA 条目）

| QA 条目 | 处理 |
| --- | --- |
| **[阻断] 4 组口径**：E-Hentai 组没进收藏操作入口 | panel-local / dialog-single / dialog-batch / copy-to 四屏列表末尾补 E-Hentai 组（同人 CG 12 / 画集 8 / 写真集 5，均未勾选）。列表变长进入滚动区（高度预算不变）：panel-local 滚动内容三组 382 → 四组 504（含新增的列表顶部 8）；两个对话框 40vh 列表可滚；copy-to 滚动区 379 → 内容 488 可滚。改后全量复测通过。 |
| [重要] 多选 → picker 说明错位 | move-picker「把选中的收藏夹移到目标分组」、copy-picker「把选中的收藏夹复制到目标分组」（通用措辞，单夹 / 多夹两个入口共用）。 |
| [重要] copy-picker 说明与「默认（当前组）可选」矛盾 | 说明不再写「另一个分组」；默认行允许选、右侧标「当前」badge（不用 `.folder-row--current`）。 |
| [重要] new-folder 重名规则写窄 | 「收藏夹名不能与同一分组内的其它收藏夹重名」→「收藏夹名不能与其它收藏夹重名」（夹名跨组全局唯一）。 |
| [重要] panel-empty 缺归属行 + 提示行空转 | 输入框下补与 panel-local 一致的「将建在 默认 分组」；提示行改「新建收藏夹后会自动勾选」。重排空态/新建区间距让 390×844 不需滚动（内容 269 ≤ 滚动区 287），矮屏 media query 保持有效。 |
| [重要] panel-network「本地备份」语义矛盾 | 删「本地备份 / 仅本地可见」，三项统一为 Picacg 平台收藏夹：我的收藏 214 / 稍后再看 12 / 未分类 36。`panel-network-tabs` 的 Picacg 段同步。 |
| [重要] multi-select「已选 2」与 BRIEF 屏 13 不一致 | BRIEF 已由统筹方同步为「已选 2」；HTML 保持 2 选中 + 1 未选中，并给三张卡补 `role="checkbox"` + `aria-checked`。 |
| [建议] folder-menu hint「3 个分组」易与顶栏「4 个分组」矛盾 | 改「3 个可选」（除当前组外的目标数）。 |
| [建议] 对话框 `aria-modal` 不一致 | new-folder 改 `true`（与两个本地收藏对话框一致）。底部面板/picker 按 M3 sheet 语义保持 `false`。 |
| [建议] 示例名与真实夹名冲突 | panel-local / panel-empty / new-folder 的 placeholder 统一「例如：2024 冬 新刊」。 |
| [建议] panel-empty `<title>` 屏名 | 「空库」→「还没有收藏夹」（与 BRIEF 屏名一致，也避免读成整个本地库为空）。 |
| [建议] 平台页签变体的术语/文案 | panel-network-tabs：`<title>` 与注释「平台分组栏」→「平台页签栏」（平台的「平台」与收藏夹的「分组」不混用）；Pixiv 段「收藏夹」→「我的收藏」、「已同步 · 1 个」→「已同步 · 1 本」。 |
| [建议] 变体面板高度/重复样式/渐隐 | panel-network-tabs 62% → 54%（消除列表下 76 空白）；`.ctrl`（视觉隐藏但仍可聚焦的 radio）抽进 app.css，两个变体删局部重复；`.tabbar__scroll` 渐隐改两端。 |
| [建议] 链接闭环语义与场景不符 | 不改 HTML（BRIEF §9 指定），统一登记在 §9「已知限制」。 |
| [建议] new-folder 单态被复用 | 不改 HTML，登记在 §9（真实实现里按调用点参数化 title / nameLabel / confirmLabel）。 |
| [建议] 对话框 inline 新建 | 设计稿按 BRIEF §9 保留「新建收藏夹 → new-folder」跳屏，登记在 §9。 |

### 11.2 未采纳的建议及理由

- **对话框列表加「已勾选表示这本已在其中」说明**：对话框内容已经很高（4 组 9 夹，40vh 列表必须滚），加一行会再挤一档；且勾选语义在按钮文案里已可推断。
- **panel-local 提示行扩展成「勾选、取消勾选或新建收藏夹后点完成生效」**：文案偏长、首屏提示行只留一行更干净，BRIEF 指定现文案。
- **背景页操作第 5 项「档位」改「视图/布局」**：6 个收藏页背景已统一，且这是从真实收藏页带来的既有操作名（task-7 已按多数版定为「档位」），本轮不动以免连锁改 6 屏。
- **group-menu 菜单项/底部小字改写**（「收藏夹排序（当前分组）」「仅默认分组不可删除」）：BRIEF 屏 9 指定现文案，保持与 BRIEF 一致。
- **给 6 个面板/对话框统一加「选择…后点主按钮生效」提示行**：会改变屏规格且增加高度，收益低。
- **补「加载中 / 错误 / 暂无平台收藏夹」「重命名默认组」等状态屏**：超出 BRIEF 的 13 屏范围，登记为后续可补。

### 11.3 最终复检结论

- **`check_design` 全量 15 个 HTML × 390×844：0 问题**（无截断 / 叠字 / 对比度 / 固定栏压内容 / 死链）。
- **375×667 / 430×932 全量：仅 dialog-single / dialog-batch 在 430×932 各 1 条误报**——
  「列表里 E-Hentai 首行的数量与底部主按钮 bbox 重叠」。这是滚动容器（`.dialog__scroll`
  `max-height: 40vh`、内容 9 个夹必须滚）的裁剪区域外内容仍占 bbox 导致的几何误报：
  `look_design` 430×932 实测截图里列表在对话框内滚动、最后可见行被正常裁切、
  「新建收藏夹」与底部按钮完整不被压。390 / 375 两种尺寸均 0 问题。
  已确认无法通过调间距彻底消除（4 组 9 夹在 72vh 的对话框内必须滚动，BRIEF §4.4 指定
  `max-height: 40vh`），按「既定滚动设计 + 误报」接受。
- **两个交互变体的 `:checked` 链未破坏**：`look_design` 实测 `copy-to-tabs`（禁漫 tab 选中 +
  同人志行选中）与 `panel-network-tabs`（Picacg tab 选中 + 我的收藏行选中）都由纯 CSS
  `:checked` 状态驱动（截图即证据）；`.ctrl` 抽到基座后两屏的选择器链
  （`#group-*:checked ~ .tabbar …` / `#platform-*:checked ~ .sheet__scroll …` /
  `.ctrl:checked + .folder-row`）未改动。
- 另：panel-local 首屏在补第 4 组后，列表顶部留 8 让前三组刚好占满滚动区、
  E-Hentai 组头落在裁切线外——首屏截图干净，滚动即可看到第四组与新建区。
  （此结构已在 task-12 的分组栏升级中替换，见 §7-24。）

---

## 12. 分组栏交互版升级记录（task-12，2026-11-14）

**触发**：用户点开 `panel-local.html` 后反馈「点到本地的交互后怎么就还是之前旧的样式
没有我要的那种探索分组栏」——他要的是**所有正式屏都用探索页那种分组栏并且能点**，
不是只在变体里演示。

### 12.1 改了什么

| 文件 | 改动 |
| --- | --- |
| `panel-local.html` | 重写为「页签 → 分组栏（4 组）→ 当前组复选框列表 → 常驻新建区 → 完成」。面板 68%；分组栏 `#local-group-x:checked ~` 切选中态与列表；复选框行由基座 `.ctrl:checked + .folder-row` 驱动；归属行随当前分组变（4 条 owner-line） |
| `panel-network.html` | 一度并入原 `panel-network-tabs.html`（平台页签栏 6 平台）；**同日后按用户纠正改为单源形态**（删平台栏，只列当前源 Picacg 的平台收藏夹 radio，面板 52%），见 §12.4 |
| `dialog-single.html` | 列表区改为「分组栏（4 组）+ 当前组复选框」，不再有 40vh 滚动区；保留新建入口与取消 / 添加到所选收藏夹；初始勾选「全部收藏」「单行本」 |
| `dialog-batch.html` | 同上；初始停在禁漫组（同人志已勾），自建组 Pixiv 插画预勾选 |
| `copy-to.html` | 并入原 `copy-to-tabs.html`：分组栏（4 组）+ 当前组 radio；默认组「单行本」为来源行（disabled + `.folder-row--current` + 「来源」badge）；面板 52%；默认选中「禁漫 / 同人志」 |
| `app.css` | 新增 `.ctrl:checked + .folder-row` 一整套选中态（浅主色底 / 实心勾选或 radio / on-primary-soft 文字 / 焦点环 / disabled 行不可点），正式屏不再各写一份 |
| `panel-network-tabs.html` / `copy-to-tabs.html` | **删除**（内容已并入正式屏，画布上不再有重复） |
| `DESIGN.md` | 屏清单回到 13 屏并注明「全部为分组栏交互版」；§5.3 / §5.4 / §5.6 / §6 的骨架与类说明同步；新增 §7-24（覆盖旧的高度/滚动结构描述）与本记录 |

### 12.2 验证

- **`check_design` 全量 13 屏 × 390×844：0 问题**（无截断 / 叠字 / 对比度 / 固定栏压内容 / 死链）。
- **13 屏 × 375×667 与 430×932：0 问题**（含 panel-network 375 下平台收藏夹在滚动区可滚）。
- **`look_design` 逐屏 top 全部看过**（13 屏分两批），另加 `at=bottom` 复核 panel-local / copy-to
  （copy-to 正常；panel-local 的 bottom 截图触发工具内部错误 `Cannot read properties of
  undefined (reading 'settle')`，top 已多次验证、check 的滚动区结论也正常）。
- **交互真点验证**（无头浏览器不支持模拟点击，用「临时改 `checked` 初值 → 截图 → 还原」验证
  选择器链真实生效，还原后已复测）：
  ① `panel-local` 把 checked 从默认组切到 E-Hentai：分组栏下划线移到 E-Hentai、列表切换为
  同人 CG / 画集 / 写真集、归属行变「将建在 E-Hentai 分组」——三条链全部生效；
  ② `panel-network` 把 checked 从 Picacg 切到禁漫：平台栏选中态与列表同步切换
  （该平台栏属于当时的设计错误，已在 task-13 删除，见 §12.4）；
  ③ `copy-to` 把 checked 从禁漫切到默认组：默认组 tab 选中、列表切为「全部收藏（可选）+
  单行本（来源行：浅底 + 中性 radio + 来源 badge）」，来源禁用态正确；
  ④ 勾选 / 单选态：`dialog-batch` 初始「同人志已勾 / Cosplay 未勾」、`dialog-single` 初始两行
  勾选、`copy-to` 同人志单选实心收音机——`.ctrl:checked + .folder-row` 系列渲染正确。
- 真链接：网络 ↔ 本地页签、完成 / 新建 / 取消 / 复制等链接均可达（`check_design` 跳转检查通过）。

### 12.3 剩余问题

无。13 屏 × 3 种尺寸 check 均 0 问题；分组栏、勾选、单选都是纯 CSS 且已验证生效。
（`panel-local` 的 `at=bottom` 是截图工具在「页面无滚动」时的内部报错，不是页面问题。）

### 12.4 纠正：网络页签恢复单源（task-13，2026-11-14）

**用户指出的错误**：「网络不是这样的，因为人家是单源的，所以网络源的这个不成立分组栏」
——收藏面板是从某一个源的漫画详情页打开的，网络收藏只服务当前这一个平台；
跨平台切换的平台页签栏在这一页上不成立。

**修复**（只动 `panel-network.html` + 本文档，其它 12 屏未动）：

- 删掉平台页签栏（`.tabbar` + 6 个平台的隐藏 radio / tabpanel 切换结构）。
- 恢复单源形态：面板页签「网络」选中 → 说明行「Picacg 的平台收藏夹」（cloud 图标）→
  当前源平台收藏夹 **radio 单选**（我的收藏 214 本（初始选中）/ 稍后再看 12 本 /
  未分类 36 本）→ 底部「收藏」→ `panel-local.html`。
- 面板 **52%**（439）：把手 20 + 页签 56 + 说明行 28 + 列表区 254 + 底栏 81；
  3 行两行式收藏夹（238）刚好放下，一屏放得下；375×667 下列表在滚动区可滚、底栏常驻。
- 行可点选中的纯 CSS 交互**保留**：隐藏 radio + 紧邻 `label.folder-row`，
  选中态仍由基座 `.ctrl:checked + .folder-row` 画出来（和第 12 屏同一套），只是不再「切平台」。
- **边界写进 §4b / §6 / §7-25**：分组栏只用于「分组 → 收藏夹」多组结构（本地页签、
  两个本地收藏对话框、复制到收藏夹）；网络页签单源，不做平台栏，也不要再写「平台分组栏」。

**复检**：`check_design` panel-network × 390×844 + 375×667 均 0 问题（无截断 / 叠字 /
对比度 / 死链）；`look_design` top 确认：页签 → 说明行 → 3 行 radio（我的收藏选中）→
收藏按钮，无平台栏、无多余空白。其它 12 屏未改动、未重测（上一轮结论仍有效）。
