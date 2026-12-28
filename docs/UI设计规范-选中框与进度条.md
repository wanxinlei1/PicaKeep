状态: 设计已定（实现待排期）
创建时间: 2026-10-19 13:20
适用范围: 收藏夹 / 已下载 / 下载管理器 的漫画卡片与多选选中框
预览: `build/selection-frame-styles-preview.png`
生成器: `test/ui_preview/selection_frame_styles_preview_test.dart`

# UI 设计规范 · 选中框与进度条

本文件记录 2026-10-19 与用户确认的视觉口径。它是**设计规范**，不是实施计划；
具体排期与代码改动另开计划，不在这里写执行步骤。

## 1. 选中框（三页统一）

| 项目 | 规范值 |
| --- | --- |
| 外边距 | 框**外** 2（竖）/ 4（横），即网格/列表的 margin |
| 框位置 | **贴卡片外沿**，不留内缝 |
| 圆角 | 与卡片同心：卡片 16 → 框 16（收藏夹卡片 12 → 框 12） |
| 描边 | 1.2dp，`primary` @ 75% |
| 填充 | `primary` @ 14%，铺满整卡 |
| 渐变 | 无 |
| 阴影 | 无 |

要点：

- 收藏夹的 2/4 是 `AnimatedContainer` 的 **margin**（`local_favorites.dart:1264-1285`），
  在框外；框本身紧贴 tile 外沿。已下载 / 管理器拟改照此办理，**不要**再做成
  “框外扩 + 框与卡片之间留 2/4 内缝”。
- 现状对照（仅记录，不在本规范内）：
  - 已下载：`3px` 内缩 + 圆角 13 + 1.6 全色 + `.22` 填充 + `.14→.28` 渐变
    （`download_page.dart:975-1020`），框间距 10。
  - 下载管理器：整卡 0 内缩 + 圆角 16 + 1.6 全色 + `.22` 填充 + 渐变
    （`downloading_page.dart:450-488`），框间距 16。
  - 收藏夹：框间距 4。
- 拟改后三页框间距都应为 **4（竖）/ 8（横）**；落地时已下载列表内边距
  `Padding(all: 2)` 要改成 4/2，管理器列表 `Padding(vertical: 8, horizontal: 12)`
  要改成 2/4。

## 2. 卡片组件（同源）

- 收藏夹与已下载**本来就是同一个漫画卡片组件**：`DownloadedComicTile`
  （`lib/components/comic_tile.dart:18`）。
  - 收藏夹：`_LocalFavoriteDownloadedComicTile extends DownloadedComicTile`
    （`local_favorites.dart:960`）
  - 已下载：`_DownloadedPageComicTile extends DownloadedComicTile`
    （`download_page.dart:418`）
  - 详细档同走 `_buildDetailedMode`（`comic_tile.dart:227-275`）。
- 下载管理器拟改**复用同一详细档**，只额外加进度区；不另起一套卡片。
- `author` / `tag` / `descriptionLeading` / `badge` 是可选参数：管理器取不到
  就不渲染，卡片骨架（封面、标题、角标、进度）不变。

## 3. 进度条

### 3.1 静态样式

| 项目 | 规范值 |
| --- | --- |
| 高度 | **4dp** |
| 形状 | **两端全圆角**（胶囊）；填充末端也必须是圆角 |
| 填充色 | `primary` |
| 底槽色 | `#E7E0EC` |
| 文案 | 条上方一行：`已下载 x/y · 速度`（8.2dp，`onSurfaceVariant`） |

> 不要用 `LinearProgressIndicator` 直接出图：它的填充是矩形，末端会露直角。
> 预览里用自绘 `_RoundedProgress`（底槽 + 填充都是 `BorderRadius.circular(height/2)`）。

### 3.2 进度增长（非线性，已定稿）

**不做线性映射**：条长不等于「已下载字节 / 总字节」的直接比例。

采用「**真实进度作目标值、显示进度指数平滑追赶**」，即 ease-out 风格的平滑过渡：

```text
p_display(t+1) = p_display(t) + α · (p_real(t) − p_display(t))
```

- 真实进度突变时显示值不会瞬跳；真实进度停住时显示值逐渐逼近，不会永远差一截。
- `α` 建议 **0.12–0.18**（60fps 下约 0.2–0.4s 收敛）；更稳的写法用时间基准
  `p += (p_real − p) · (1 − exp(−dt/τ))`，`τ ≈ 0.25s`，避免帧率影响速度。
- **收尾**：`p_real ≥ 1` 时强制收敛到 `1.0`；可在最后 2% 放慢，避免“99% 卡很久”
  后突然到 100%。完成态必须显示 100%，不能停在 99%。
- **不确定态**（总大小未知）：用非线性循环扫动/脉冲，不显示假百分比。
- **实现位置**：放在进度条 widget 内部（`AnimationController` / `ValueNotifier`
  局部刷新），不要每帧重建整张卡片或整个列表。
- 纯线性只适合速度稳定、追求机械匀速的场景，不适合下载这种变速过程。

该规则同时适用于下载管理器与任何展示下载进度的卡片。

## 4. 预览

```powershell
flutter test test/ui_preview/selection_frame_styles_preview_test.dart `
  --dart-define=SELECTION_FRAME_PREVIEW=true `
  --plain-name "renders selection frame styles preview"
```

输出 `build/selection-frame-styles-preview.png`，逻辑 390 宽、`pixelRatio: 2`。
当前为 780 × 3890 px（逻辑 390 × 1945）。

预览是**样式示意**：卡片按真实布局常量重建，不连接收藏库/下载库；图注已写明
「字段齐全的排版示意，管理器取不到就不渲染」。

## 5. 未决项

- 本文件位置：项目此前没有 UI 设计规范文件；若你心里的“设计文档”是别的路径，
  把路径给我，我把这三节整体搬过去。
- 非线性曲线已定：指数平滑追赶 + ease-out 收尾；`α` / `τ` 在实现时按 60fps 实测调。
- 已下载 `Padding(all: 2)` → 4/2、管理器 `Padding(12, 8)` → 2/4 的落地范围，
  需要与 055 的“已下载保留 3px 内缩”结论一起复核。
