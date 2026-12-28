# 收藏操作界面 · 浅色设计稿 · 设计纲要（BRIEF）

状态：设计纲要（13 屏共用，所有屏作者先读这份）
创建时间：2026-11-14
产品：PicaKeep（本地漫画收藏管理 App，Flutter / Material 3）
画幅：App · 390×844（iPhone 15 逻辑尺寸）
设计目录：`design/favorite-ops-light/`
配套调研：`docs/调研/04-调研-收藏操作界面现状.md`（**先读，只读这一份就够**）

---

## 0. 这份文档怎么用

- 本套设计稿有 13 个正式屏 + 2 个交互变体（`copy-to-tabs.html`、`panel-network-tabs.html`，纯 CSS 可点、用于对比演示）。所有屏幕共用 `tokens.css`、`app.css`、`icons.svg`，由基座作者一次性写完；各屏作者**只写自己的 HTML**，不改这三个文件。
- **分组数据统一为 4 个**（默认 / 禁漫 / 自建 / E-Hentai，共 9 个收藏夹），所有收藏操作界面都必须能选到任意分组的夹——这是本套稿「分组感知」命题的底线。
- 每屏一个 HTML，放在 `design/favorite-ops-light/` 下，用真链接互相串联（不是死图）。
- 文案、数据、用词一律按本文件第 5、10 节；不要自己发明收藏夹名或术语。
- 有拿不准的地方：按本文件与调研文档的判断做，不要引入新的设计方向。

---

## 1. 背景：这次设计要解决什么

调研文档的结论：收藏页已经是「分组 → 收藏夹」两级结构，但**所有收藏操作入口仍然只读一个扁平的收藏夹名列表**——
本地页签、本地收藏对话框、夹内「复制到」都不感知分组，新建夹一律落默认组。同一产品里两套数据源，界面却只画得出一维。

所以本套设计稿的核心命题只有一句话：

> **让收藏操作界面具备分组感知，同时统一术语、修掉现状别扭之处。**

具体到设计上要体现这四件事：

1. **分组可见**：收藏面板/收藏对话框里的收藏夹按分组分区展示，组名和夹数一眼可读，不再是一根扁平长列表。
2. **归属明确**：新建收藏夹时明确写出「将建在哪个分组」；从某个分组里新建时默认落该组，不悄悄丢进默认组。
3. **术语统一**：组 = **分组**，夹 = **收藏夹**。不再出现「文件夹」当夹、「夹」当组的混用。
4. **主操作清晰**：面板/对话框底部永远只有一个主按钮，文案随状态变化（收藏 / 取消收藏 / 完成）。

另外保留现状里做得对的部分：网络/本地双页签、勾选即生效的语义、面板可拖拽、按钮文案随 diff 变化。

---

## 2. 设计方向（已定，不要改）

- **浅色**。这一套是浅色稿，深色稿另有一套（`design/favorite-group-dark/`），不要混进来。
- 移动端 App 质感，Material 3 语义结构（surface / primary / outline），但**视觉上克制、干净、信息密度适中**，不要做成网页。
- 只用系统字体栈，不做杂志风、不做编辑排版、不用衬线大标题。
- 一屏一个视觉焦点。面板和对话框里，焦点永远是「收藏夹列表 + 底部主按钮」，不要用装饰抢戏。
- 明令禁止的 AI 味：紫蓝渐变、霓虹、玻璃拟态、emoji 当图标、装饰圆斑、波浪、每张卡片都大阴影、口号式文案（「赋能」「一站式」）、米色奶油底衬线标题。

---

## 3. 设计语言

### 3.1 颜色（全部走 `tokens.css` 变量，页面里禁止写死颜色）

**主色不要自造品牌色**：应用本身用 Material 3 `ColorScheme.fromSeed`，并且支持 Android 动态取色
（跟随壁纸）。本套稿子以**应用默认的蓝色主题**为基准，色值取自 Flutter 3.41.6 实测的
`ColorScheme.fromSeed(seedColor: Colors.blue)` 浅色 scheme（下表已核对），语义角色与 M3 对齐，
将来落回 lib 时能一对一映射到 `ColorScheme`。设计稿里不得引入新的品牌色相。

| 变量 | 值（M3 角色） | 用途 |
| --- | --- | --- |
| `--color-surface` | `#f8f9ff`（surface） | 页面底 |
| `--color-surface-lowest` | `#ffffff`（surfaceContainerLowest） | 卡片、底部面板、对话框、菜单 |
| `--color-surface-low` | `#f2f3fa`（surfaceContainerLow） | 输入框底、次级表面、组头底色 |
| `--color-surface-container` | `#eceef4`（surfaceContainer） | chip 底、提示底、按压底 |
| `--color-surface-high` | `#e6e8ee`（surfaceContainerHigh） | 悬浮/按下更深一档 |
| `--color-on-surface` | `#191c20`（onSurface） | 主文字 |
| `--color-on-surface-variant` | `#43474e`（onSurfaceVariant） | 次一级文字、列表正文 |
| `--color-outline` | `#73777f`（outline） | 说明文字 / muted（白底 4.6:1，可用） |
| `--color-outline-variant` | `#c3c7cf`（outlineVariant） | 分割线、卡片描边、输入框描边 |
| `--color-primary` | `#36618e`（primary） | 主按钮、复选框、选中、当前页签指示器、链接 |
| `--color-on-primary` | `#ffffff`（onPrimary） | 主色上的文字 |
| `--color-primary-container` | `#d1e4ff`（primaryContainer） | 选中行底、浅主色底 |
| `--color-on-primary-container` | `#194975`（onPrimaryContainer） | 浅主色底上的文字 |
| `--color-secondary-container` | `#d7e3f7` | 次级标签/角标底 |
| `--color-on-secondary-container` | `#3b4858` | 次级标签上的文字 |
| `--color-error` | `#ba1a1a`（error） | 删除类动作 |
| `--color-on-error` | `#ffffff` | 危险按钮上的字 |
| `--color-error-container` | `#ffdad6`（errorContainer） | 危险动作浅底（悬停） |
| `--color-on-error-container` | `#93000a` | 危险浅底上的文字 |
| `--color-inverse-surface` | `#2e3135` | 深色提示条（Snackbar 用） |

规则：主色只出现在「主按钮 / 选中复选框与 radio / 当前页签指示器 / 选中行底 / 链接」。
60 中性 – 30 白 – 10 主色。危险色只在删除类菜单项上出现。
**不写 `oklch()`、不写渐变、不新增色相**——M3 这套色本身带轻微冷调，已经够用。

### 3.2 字体与字号

字体栈：
`-apple-system, BlinkMacSystemFont, "PingFang SC", "HarmonyOS Sans SC", "MiSans", "Microsoft YaHei", system-ui, sans-serif`
数字统一加 `font-variant-numeric: tabular-nums`。

| 变量 | 值 | 用途 |
| --- | --- | --- |
| `--text-xs` | `11px` | 角标、辅助说明 |
| `--text-sm` | `12.5px` | 说明、组头小字 |
| `--text-md` | `14px` | 列表次要行、按钮小字 |
| `--text-base` | `15px` | 正文、列表主文字 |
| `--text-lg` | `17px` | 对话框标题、面板标题 |
| `--text-xl` | `20px` | 大标题（顶栏） |
| `--text-2xl` | `24px` | 极少用（大数字） |

字重只用 400 / 500 / 600；标题最大 600，不用 700。中文正文行高 1.6，标题行高 1.25，大标题字距 `-0.01em`。

### 3.3 间距 / 圆角 / 阴影

- 间距：`--space-1: 4px`、`--space-2: 8px`、`--space-3: 12px`、`--space-4: 16px`、`--space-5: 24px`、`--space-6: 32px`、`--space-7: 48px`。全部 4/8 倍数。
- 圆角：`--radius-xs: 6px`、`--radius-sm: 8px`、`--radius-md: 12px`、`--radius-lg: 16px`、`--radius-xl: 24px`、`--radius-sheet: 28px`（底部面板顶部）、`--radius-full: 999px`。
- 阴影：`--shadow-sm: 0 1px 2px rgba(16,24,40,.06)`；`--shadow-md: 0 8px 24px rgba(16,24,40,.10)`；`--shadow-lg: 0 24px 64px rgba(16,24,40,.22)`。阴影只给浮层（面板、对话框、菜单），卡片刻意不加阴影，靠 `--color-outline-variant` 描边分层。
- 遮罩：`rgba(16, 24, 40, .45)`（M3 scrim 加一点冷调），盖住背景页。

### 3.4 图标

统一线性图标：24 网格、线宽 1.75、圆角端点，`stroke="currentColor"`，全部放进 `icons.svg` 的 `<symbol>`，页面用 `<svg><use href="icons.svg#i-xxx"></use></svg>` 引用。**禁止 emoji、禁止填充风格混杂**。唯一例外：`i-check`（对勾）可以用 `fill="currentColor"` 的粗对勾，因为它在复选框里。

### 3.5 动效

设计稿是静态的，但过渡一律 200ms `cubic-bezier(.2,.8,.2,1)`；`@media (prefers-reduced-motion: reduce)` 里关掉。不要写 JS。

---

## 4. 全局框架

### 4.1 手机外壳（每屏一模一样）

```
.screen            390 宽、min-height 844、padding-top 54、padding-bottom 34
  .status-bar      绝对定位顶部 54 高：左 9:41，右 信号/wifi/电池
  ...页面内容...
  .home-indicator  绝对定位底部：134×5 圆条，居中，8px 离底
```

### 4.2 三层结构

本套设计稿的界面大多是「浮层」：底部面板（bottom sheet）、对话框（dialog）、锚定菜单（menu）。统一画法：

```
.backdrop           背景页：被压暗的真实页面（详情页 / 收藏页 / 下载页 / 夹内容页）
.backdrop .scrim    遮罩：rgba(16,24,40,.45)，绝对定位盖住整个屏幕
.sheet / .dialog / .menu   浮层：白面、阴影、圆角
```

背景页只作为氛围与场景说明，**必须压暗到看不清细节的程度**，不能抢焦点。背景页用 CSS 画，不引外网图、不用照片。

`app.css` 里提供四种背景页变体（由基座作者实现，各屏直接引用）：

- `.backdrop--detail`：在线漫画详情页（顶栏返回、封面、标题、作者、标签、开始阅读按钮）
- `.backdrop--favorites`：收藏页（顶栏、网络收藏行、操作按钮、分组 chip 行、双列夹网格）
- `.backdrop--downloads`：下载页（顶栏「下载」、分段「已下载/下载中」、漫画行列表）
- `.backdrop--folder`：夹内容页（顶栏「单行本 18 本」、双列漫画封面网格）

封面一律用 CSS 抽象封面：**背景 `linear-gradient` 色块 + 一个几何装饰（斜线/圆/网格）+ 封面文字**。色板只从这几个里挑：`#2f4858` `#5b7c99` `#8c6a5d` `#a3705f` `#6b5b95` `#3d6b5a` `#7a5c6e` `#4a5568`。不要画插画、不要用外网图。

### 4.3 底部面板（`.sheet`）

- 从屏幕底部升起，宽度 100%；高度用 `--sheet-height`（默认 `68%`，即约 574px）；顶部圆角 `--radius-sheet`；`background: var(--color-surface)`；`box-shadow: var(--shadow-lg)`。
- 顶部拖拽把手：`4px × 36px` 圆条，`--color-line-strong`，居中，上边距 8px。
- 面板内部：页签行（56 高）→ 提示行（可选）→ 滚动内容区（`flex: 1; overflow-y: auto;`）→ 底部固定按钮区（`padding: 12px 16px 8px; border-top: 1px solid var(--color-line);`）。
- 底部按钮区**常驻**，不随内容滚动。

### 4.4 对话框（`.dialog`）

- 居中，宽 `calc(100% - 48px)`（= 342px），`max-height: 72vh`，圆角 `--radius-xl`（24），白面，`--shadow-lg`，内边距 24 16 16。
- 标题 17px/600；说明 12.5px muted；内容区可滚动；底部按钮行右对齐（取消在左、主操作在右），按钮最小高 44。
- 对话框里出现列表时：列表区 `max-height: 40vh; overflow-y: auto;`，行高 48。

### 4.5 菜单（`.menu`）

- 宽 208–224px，圆角 `--radius-lg`（16），白面，`--shadow-lg`，内边距 6。
- 菜单头（可选）：`padding: 6px 8px 8px; border-bottom: 1px solid var(--color-line); margin-bottom: 4px;` 内容为「对象类型 + 名称 + 数量」。
- 菜单项 44 高、图标 18、文字 14、圆角 8、悬停 `--color-surface-3`；危险项文字/图标 `--color-danger`，悬停 `--color-danger-soft`。
- 菜单尾部可以有一行小字说明（例如删除分组的后果），12.5px muted。

### 4.6 页签（面板内）

沿用 Material 的 TabBar 语义：两枚文字页签「网络」「本地」，高度 56，等宽；选中项 `--color-text` + 600，未选中 `--color-muted`；下划线指示器 `3px` 高、宽 40、`--color-primary`、圆角 2、位于页签文字下方 8px。**不要用分段控件（segmented）做面板页签**——分段控件留给对话框里的二选一（如「收藏夹 / 分组」）。

---

## 5. 术语与文案规范

| 概念 | 本套稿统一用词 | 禁止出现 |
| --- | --- | --- |
| 组的 UI 名 | **分组** | 「组」「文件夹」 |
| 夹的 UI 名 | **收藏夹** | 「文件夹」「夹」 |
| 默认分组 | **默认** | 「默认组」「默认分组」当名字用（说明文字里可以写「默认分组」） |
| 平台收藏夹 | 平台收藏夹 | 「网络收藏夹」（页签叫「网络」可以） |

其它文案规则：

- 按钮：主操作用动词短语（「收藏」「完成」「新建并选中」「添加到所选收藏夹」「移动」「复制」）；取消固定写「取消」。
- 提示行：「勾选收藏夹后点「完成」生效」；「这本已在 2 个收藏夹里」。
- 空态要有标题 + 一句说明 + 一个行动按钮。
- 错误/边界：重名提示「收藏夹名不能与同一分组内的其它收藏夹重名」；空名「请输入收藏夹名称」；网络未登录「登录 Picacg 后可使用平台收藏」。
- 数字与中文之间加空格（「7 个收藏夹」「已选 3 本」）。标点用全角。
- 不要写「示例」「标题一」「Lorem」这类占位文字。

---

## 6. 屏清单与逐屏规格（13 屏）

画布按创建顺序排列；下面的顺序就是叙事顺序。每屏 `<title>` 用「屏名 · PicaKeep」。

### 屏 1 · `panel-local.html` — 收藏面板 · 本地页签（**核心屏，基座作者写**）

场景：在线漫画详情页点「收藏」→ 底部面板升起，停在「本地」页签。

- 背景：`.backdrop--detail`（封面 + 「葬送のフリーレン」+ 作者 + 标签）。
- 面板 68%：
  - 拖拽把手
  - 页签：「网络」（未选）/「本地」（选中，下划线）
  - 提示行：「勾选收藏夹后点「完成」生效」
  - 滚动区按分组分区，共 **4 个分组**（收藏操作必须能选到任意分组的夹）：
    1. **默认**（组头：`默认` + `2 个收藏夹`）→ 夹行：`全部收藏`（42，已勾选）、`单行本`（18，已勾选）
    2. **禁漫**（`2 个收藏夹`）→ `同人志`（7）、`Cosplay`（3）
    3. **自建**（`2 个收藏夹`）→ `Pixiv 插画`（126）、`已下载`（9）
    4. **E-Hentai**（`3 个收藏夹`）→ `同人 CG`（12）、`画集`（8）、`写真集`（5）
  - 已勾选的夹行：整行浅主色底（`--color-primary-soft`）+ 复选框实心主色对勾 + 夹名 500。未选中行白底、复选框描边。
  - 夹行结构：复选框（20×20）+ 夹图标（18，muted）+ 夹名（15）+ 数量（12.5，muted，右侧）+ （可选）右侧「已在 2 个收藏夹」小字不做，别堆。
  - 滚动区末尾：新建区 → 一条分隔线；输入框（label「新收藏夹名称」，placeholder「例如：单行本」）；下方一行归属说明：「将建在 **默认** 分组」；按钮「新建并选中」（描边主色，44 高，全宽）。
  - 底部固定按钮区：「完成」主按钮（全宽 48 高，`--color-primary`，白字）。
- 链接：页签「网络」→ `panel-network.html`；「完成」→ `panel-local.html` 自己（设计稿闭环）；新建按钮 → `new-folder.html`。

**本屏要立住的视觉**：分组标题与夹行的层次（组头是小号 600 + muted，夹行是 15px 主文字），以及「已勾选」的浅主色底。这是全套路演的第一眼，务必干净。

### 屏 2 · `panel-network.html` — 收藏面板 · 网络页签

- 背景同屏 1。
- 面板 62%：页签「网络」（选中）/「本地」。
- 内容：一行说明「Picacg 的平台收藏夹」→ 单选列表（圆形 radio）：
  - `我的收藏`（选中，radio 实心主色）— 副文字「已同步 · 214 本」
  - `稍后再看`（未选中）— 副文字「已同步 · 12 本」
  - `本地备份`（未选中）— 副文字「仅本地可见」
- 底部按钮：「收藏」（主按钮）。
- 链接：页签「本地」→ `panel-local.html`。

### 屏 3 · `panel-login.html` — 收藏面板 · 网络页签 · 未登录

- 背景同屏 1。
- 面板 52%：页签「网络」（选中）。
- 内容为未登录态：锁图标（`--color-muted`，40×40）+ 标题「登录 Picacg 后可使用平台收藏」+ 说明「本地收藏不受影响，可切到「本地」页签直接收藏」+ 主按钮「登录 Picacg」。
- 底部不出现主按钮（避免两个主操作）。
- 链接：页签「本地」→ `panel-local.html`；日志按钮 → `panel-network.html`（设计稿里当已登录态）。

### 屏 4 · `panel-empty.html` — 收藏面板 · 本地页签 · 还没有收藏夹

- 背景同屏 1。
- 面板 56%：页签「本地」（选中）。
- 提示行仍保留。内容为空态：文件夹图标（40，muted）+ 标题「还没有收藏夹」+ 说明「新建一个收藏夹，把漫画收进来」+ 新建输入框（label「新收藏夹名称」）+ 按钮「新建并选中」。
- 底部固定按钮：「完成」（主按钮，可点但无勾选）。
- 链接：输入框旁的「新建并选中」→ `new-folder.html`。

### 屏 5 · `dialog-single.html` — 本地收藏对话框 · 单本

场景：本地详情页单本 → AlertDialog。

- 背景：`.backdrop--detail`（本地漫画，标题「チェンソーマン 第 2 部」）。
- 对话框：
  - 标题「添加到本地收藏」
  - 副标题（12.5 muted）「チェンソーマン 第 2 部 · 第 1 话」
  - 列表（max-height 40vh，按分组分区，组头小字）：默认 → 全部收藏（已勾）、单行本（已勾）；禁漫 → 同人志、Cosplay；自建 → Pixiv 插画、已下载；E-Hentai → 同人 CG、画集、写真集
  - 列表下方一行「新建收藏夹」文字按钮（+ 图标）
  - 底部按钮：左「取消」右「添加到所选收藏夹」（主按钮；文案较长，字 13–14）
- 链接：取消 → `panel-local.html`；新建收藏夹 → `new-folder.html`。

### 屏 6 · `dialog-batch.html` — 本地收藏对话框 · 批量

场景：下载页多选 3 本 → 批量添加。

- 背景：`.backdrop--downloads`。
- 对话框：
  - 标题「添加到本地收藏」
  - 副标题「已选 3 本 · 将从下载列表加入」
  - 列表（同上分组分区）：默认 → 全部收藏、单行本；禁漫 → 同人志（已勾）、Cosplay；自建 → Pixiv 插画（已勾）、已下载；E-Hentai → 同人 CG、画集、写真集
  - 底部按钮：左「取消」右「添加到所选收藏夹」
- 链接：取消 → `panel-local.html`。

### 屏 7 · `new-folder.html` — 新建收藏夹对话框

- 背景：`.backdrop--favorites`。
- 对话框：
  - 标题「新建收藏夹」
  - 字段：label「收藏夹名称」+ 输入框（value「2024 秋 新刊」，placeholder「例如：单行本」）+ 字数提示「0 / 60」
  - 归属行（浅底 `--color-surface-2`，圆角 12，padding 12）：夹图标 + 「将建在 **默认** 分组」+ 右侧「切换」（文字按钮，主色）
  - 说明「收藏夹名不能与同一分组内的其它收藏夹重名」（12.5 muted）
  - 底部按钮：左「取消」右「新建」
- 侧重：这是全套里唯一能说明「新建时归属明确」的屏，归属行要显眼但克制。
- 链接：取消 → `panel-local.html`。

### 屏 8 · `folder-menu.html` — 收藏夹 ⋮ 菜单

- 背景：`.backdrop--favorites`（收藏页，当前分组默认）。
- 锚定菜单（贴在某个夹卡片的 ⋮ 右下方）：菜单头「收藏夹 **单行本** · 18 本」；项：重命名 / 更新卡片信息 / 移动到分组（图标箭头，右侧注「3 个分组」）/ 复制到分组 / 分隔线 / 删除（危险）。
- 链接：移动到分组 → `move-picker.html`；复制到分组 → `copy-picker.html`；重命名 → `new-folder.html`（复用命名对话框）。

### 屏 9 · `group-menu.html` — 分组管理菜单

- 背景：`.backdrop--favorites`（顶部分组 chip 行 + 右端 tune 图标）。
- 锚定菜单（贴在 tune 图标下方右对齐）：菜单头「分组管理 · 4 个分组」；项：新建分组 / 重命名分组 / 分组排序 / 收藏夹排序 / 分隔线 / 删除分组（危险，默认组不显示——菜单头小字写「默认分组不可删除」）。
- 链接：新建分组 → `new-folder.html`（作为命名对话框复用）；分组排序 → `panel-local.html`。

### 屏 10 · `move-picker.html` — 移动到分组

- 背景：`.backdrop--favorites`。
- 底部面板 52%（或对话框，二选一，本套统一用**底部面板**，与收藏操作一致）：
  - 把手 + 标题「移动到分组」+ 说明「把 **单行本** 移到另一个分组」
  - 目标分组单选列表（radio，行高 56，右侧显示该组收藏夹数）：
    - 默认（当前所在，禁用态 + 「当前」标签）
    - 禁漫（2 个收藏夹）
    - E-Hentai（3 个收藏夹）
    - 自建（2 个收藏夹）
  - 底部按钮「移动」（未选中任何目标时禁用——本屏展示选中「禁漫」的激活态）。
- 链接：确认 → `panel-local.html`；取消 → `folder-menu.html`。

### 屏 11 · `copy-picker.html` — 复制到分组

- 同屏 10，标题「复制到分组」、说明「把 **单行本** 复制一份到另一个分组」、底部按钮「复制」；列表里当前所在分组不标「当前」，而是允许复制；右端夹数。选中「自建」。
- 链接：确认 → `panel-local.html`。

### 屏 12 · `copy-to.html` — 夹内容页「复制到收藏夹」

场景：夹内容页（单行本）→ 复制到收藏夹。

- 背景：`.backdrop--folder`（顶栏「单行本」+ 副「18 本 · 默认分组」+ 双列封面网格）。
- 底部面板 64%：
  - 把手 + 标题「复制到收藏夹」+ 说明「把「单行本」的 18 本复制到另一个收藏夹」
  - 按分组分区的收藏夹列表（**不是下拉框**——这是对现状的改进）：默认 → 全部收藏、单行本（禁用，来源）；禁漫 → 同人志、Cosplay；自建 → Pixiv 插画、已下载；E-Hentai → 同人 CG、画集、写真集
  - 列表用 radio 单选；选中「同人志」
  - 底部按钮「复制」
- 链接：确认 → `panel-local.html`；取消 → `panel-local.html`。

### 屏 13 · `multi-select.html` — 收藏页多选栏

- 背景：`.backdrop--favorites`。
- 页面处于多选态：分组 chip 行下方出现多选栏（高 56，白底，上边框）：「已选 2 个收藏夹」+ 右侧三个动作「移动」「复制」「删除」。
- 夹网格里 2 个夹卡片被选中（E-Hentai 组 3 个夹中选「同人 CG」「画集」），另 1 个「写真集」未选中；选中卡描边主色 + 左上角主色对勾圆点。
- 链接：「移动」→ `move-picker.html`；「复制」→ `copy-picker.html`；「删除」→ 无（设计稿不展开确认框）。

---

## 7. 组件类名约定（`app.css` 提供，基座作者实现）

页面里**只用**这些类，缺什么先在自己的 `<style>` 里补局部样式，不要改 `app.css`：

```
.screen / .status-bar / .status-bar__icons / .home-indicator
.topbar / .topbar__back / .topbar__title / .topbar__sub / .topbar__spacer / .icon-btn
.backdrop / .backdrop--detail / .backdrop--favorites / .backdrop--downloads / .backdrop--folder / .scrim
.sheet / .sheet__handle / .sheet__head / .sheet__title / .sheet__sub / .sheet__scroll / .sheet__footer
.tabs / .tab / .tab.is-active / .tab__indicator
.dialog / .dialog__title / .dialog__sub / .dialog__scroll / .dialog__footer
.menu / .menu__head / .menu__item / .menu__item--danger / .menu__sep / .menu__note
.list / .list__row / .list__group (组头) / .list__group-title / .list__group-count
.folder-row / .folder-row__box (复选框) / .folder-row__icon / .folder-row__name / .folder-row__count
.is-checked / .is-disabled
.field / .field__label / .field__input / .field__meta
.segmented / .segmented__btn
.btn / .btn--primary / .btn--ghost / .btn--text / .btn--danger
.chip / .chipbar / .chipbar__scroll / .chip.is-active / .chip__count / .chip__star
.empty / .empty__icon / .empty__title / .empty__desc / .empty__actions
.notice / .badge / .divider
.selection-bar / .selection-bar__count / .selection-bar__actions
.cover / .cover--a … .cover--h (抽象封面，8 个色变体)
.detail / .detail__top / .detail__cover / .detail__title / .detail__meta / .detail__tags / .detail__cta
```

复选框（自绘）：20×20，圆角 6，1.5px 描边 `--color-line-strong`，白底；选中时填充 `--color-primary`，白色粗对勾（`i-check`）；禁用态整体 45% 不透明。
单选（radio）：20×20 圆形，2px 描边；选中时描边主色 + 内部 10 圆点主色。

---

## 8. 图标清单（`icons.svg` 由基座作者实现，用 `<symbol>`）

`i-back` `i-close` `i-search` `i-more`（横三点）`i-more-v`（竖三点）`i-check` `i-chevron` `i-chevron-down` `i-folder` `i-folder-new` `i-folder-off` `i-folder-move` `i-copy` `i-trash` `i-edit` `i-tune` `i-sort` `i-refresh` `i-layout` `i-cloud` `i-star` `i-lock` `i-info` `i-plus` `i-book` `i-download` `i-signal` `i-wifi` `i-battery` `i-external` `i-clock` `i-grid` `i-list` `i-tag` `i-check-circle`

画法统一：24 viewBox、`fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"`。对勾 `i-check` 例外用 `stroke-width="2.5"`。

---

## 9. 屏间导航（真链接，画布能连线）

| 从 | 到 | 触发 |
| --- | --- | --- |
| panel-local | panel-network | 页签「网络」 |
| panel-network | panel-local | 页签「本地」 |
| panel-login | panel-local | 页签「本地」 |
| panel-login | panel-network | 「登录 Picacg」按钮（设计稿当已登录） |
| panel-local / panel-empty | new-folder | 「新建并选中」/「新建收藏夹」 |
| dialog-single / dialog-batch | new-folder | 「新建收藏夹」 |
| dialog-single / dialog-batch | panel-local | 「取消」 |
| folder-menu | move-picker / copy-picker | 菜单项 |
| folder-menu | new-folder | 「重命名」 |
| group-menu | new-folder | 「新建分组」 |
| move-picker / copy-picker | folder-menu | 「取消」 |
| move-picker / copy-picker / copy-to | panel-local | 确认按钮 |
| copy-to | panel-local | 「取消」 |
| multi-select | move-picker / copy-picker | 动作 |

不存在的屏不要链（链接目标必须是上面 13 个文件之一）。

---

## 10. 数据（统一用这套，不要另编）

**分组**（4 个）：
| 分组 | 收藏夹数 |
| --- | --- |
| 默认 | 2 |
| 禁漫 | 2 |
| 自建 | 2 |
| E-Hentai | 3 |

配色不同的目的：让「分组」概念在每屏都能看到多组，证明分组感知。

**收藏夹**：
| 收藏夹 | 数量 | 所属分组 |
| --- | --- | --- |
| 全部收藏 | 42 | 默认 |
| 单行本 | 18 | 默认 |
| 同人志 | 7 | 禁漫 |
| Cosplay | 3 | 禁漫 |
| Pixiv 插画 | 126 | 自建 |
| 已下载 | 9 | 自建 |

（E-Hentai 组在需要展示第 4 组的屏里用「同人 CG」「画集」「写真集」三个夹，数量 12 / 8 / 5；**夹名全局唯一**——不要用「单行本」「同人志」，它们分别属于默认组和禁漫组。）

**漫画**：
- 在线详情页：`葬送のフリーレン`，作者「山田鐘人 / アベツカサ」，标签「奇幻」「冒险」「连载中」，评分 4.8。
- 本地单本：`チェンソーマン 第 2 部`，作者「藤本タツキ」，第 1 话。
- 夹内容页：`单行本`（18 本，默认分组），网格标题用 `葬送のフリーレン 1` 到 `葬送のフリーレン 8` 或其它知名短名；封面用抽象封面。
- 下载页：3 条下载完成记录。

**平台**：Picacg（网络收藏）、E-Hentai、禁漫、Nhentai、Pixiv、Komiic。

---

## 11. 质量红线（每屏交稿前自查）

- [ ] 颜色、字号、圆角全部用 `tokens.css` 变量，没有散落魔法值（局部 `<style>` 里可以有布局尺寸，但颜色/字号必须用变量）。
- [ ] 一屏只有一个主按钮、一个视觉焦点。
- [ ] 间距全为 4/8 倍数，同组元素间距一致，左边缘对齐。
- [ ] 正文对比度 ≥ 4.5:1（`--color-muted` 白底 4.8:1，不要用更浅的灰）。
- [ ] 文案是真实内容，中文与数字间有空格，全角标点，无错别字、无占位文字。
- [ ] 图标同一套、无 emoji、无外网图片、无 `@import`。
- [ ] 浮层不被内容顶出屏幕，底部按钮不被 safe area 或 home indicator 压住；滚动区高度算得出来（面板高度 − 头部 − 底部按钮）。
- [ ] 每个链接目标都是 13 屏之一；返回有明确去处，不用 `history.back()`。
- [ ] 不用 JS、不用 `on…` 事件属性。
- [ ] App 外壳与其它屏一致：状态栏时间 9:41、底部 home indicator、`<meta name="dsh-design" content="app">`。
- [ ] 覆盖 `prefers-reduced-motion`。

---

## 12. 协作规则

- 基座作者（A）先写 `tokens.css`、`app.css`、`icons.svg`、`tweaks.json`、`DESIGN.md` 和屏 1，**完成后其它作者才开始写**。
- 其它作者只写自己负责的 HTML 文件；**不改** `tokens.css` / `app.css` / `icons.svg` / 别人的 HTML。
- 发现基座缺组件：在自己 HTML 的 `<style>` 里补局部样式，并在交稿说明里提一句「建议基座补 xxx」，由统筹方决定是否回填。
- 所有文件只写在 `design/favorite-ops-light/` 下，不碰 `lib/`、不碰其它设计目录。
- 每屏写完后自己用无头浏览器思路检查一遍：文字不截断、不叠、不被浮层压住；量不了的地方按第 11 节自查。
