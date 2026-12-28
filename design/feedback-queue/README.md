# 操作任务队列 · 样式预览（design/feedback-queue）

PicaKeep 通用「操作任务队列」悬浮通知组件的浅色预览，手机画幅 390×844；只用于拍板样式，不是生产代码。

> 说明：本稿是 HTML 样式拍板稿。真实 Material 字体渲染、点击行为与自动消失逻辑，建议后续在项目内用可交互 Dart 预览复核；胶囊尺寸 / 颜色 / 动画时长已按 `operation_feedback.dart` 与 Pixiv 轻提示常量对齐。

## 文件清单

| 文件 | 状态 / 内容 |
| --- | --- |
| `01-waiting.html` | 等待态单条：`more_horiz` +「正在准备 3 项…」，无倒计时、不自动消失 |
| `02-completed.html` | 完成态单条：对勾 +「3 项已完成」，标注 2s 后淡出 |
| `03-failed.html` | 异常态单条：errorContainer 底 +「1 项失败 · 点击定位」，常驻不消失 |
| `04-queue.html` | 多条排队：等待 / 完成 / 异常三条混排，6px 间距 +「另有 2 项操作」 |
| `05-locate-flash.html` | 点击通知后的定位反馈：目标卡片缓慢呼吸闪两下（2.4s 循环） |
| `06-motion-notes.html` | 可选：进 / 退场、自动消失与闪烁节奏的文字说明 |
| `tokens.css` / `app.css` / `icons.svg` | 共用设计变量、样式、线性图标 |

## 关键尺寸 / 颜色（与现有 Flutter 常量对应）

- 胶囊：StadiumBorder 胶囊；padding 横向 18 / 纵向 12；图标 20 + 间距 10；文字 14。
- 浅色底 `surfaceContainerLowest` = `#ffffff`；边框 `outlineVariant` = `#c3c7cf`；阴影 `black 10% / blur 18 / offset (0, 6)`。
- 异常态底 `errorContainer` = `#ffdad6`，文字与图标 `onErrorContainer` = `#93000a`。
- 位置：左右 24px、距底 92px、底部居中；多条每条上间距 6px；同屏最多 3 条，超出时显示「另有 N 项操作」。
- 选中态（05 背景）：1.2px primary 75% 描边 + primary 14% 填充（`BatchDownloadSelectionMarker` 同口径）。
- 05 呼吸：描边 / 外发光由弱→强→弱，1.2s 一轮 × 2 次，2.4s 循环播放。

## 与现有实现的对应 / 待确认

1. `lib/components/operation_feedback.dart` 当前对 `failed / partial` 也设置了 4s retention，和「异常常驻直到处理」冲突，落地时需改为不自动移除。
2. 同一文件 `_FeedbackHost` 外层包了 `IgnorePointer`，会吞掉点击；新需求要放开整条胶囊的命中区域并接定位回调。
3. 02 的 2s 成功停留、240ms 退出与现有实现一致；04 的「3 条可见 + 另有 N 项」沿用 `visibleItems` 上限，若想放宽需另行决定。
4. 05 的呼吸强度、2 次 / 2.4s 的节奏为建议值，重点请拍板观感。
5. 「正在准备 3 项…」是占位文案，落地按实际操作换成下载 / 导出清单 / 获取信息等文案。

## Flutter 落地建议

- 胶囊直接复用 `_FeedbackCapsule` 的 StadiumBorder / 20 图标 / 14 文字；新增整条 `InkWell` 与定位回调，别改现有尺寸。
- 队列沿用 `_FeedbackHost` 的 `visibleItems`（最多 3 条）与 6px `Padding(top:)`，计数文案保留「另有 N 项操作」。
- 05 高亮建议做成独立 `AnimationController`（1.2s × 2，循环演示）驱动描边色与 `BoxShadow`，不改变条目布局。
