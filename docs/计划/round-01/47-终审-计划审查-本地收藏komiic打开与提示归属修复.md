状态: 已完成（参考、非执行）
类型: 终审
终审时间: 2026-12-02 02:08
作者: 终审子代理（v3-final-check）
被审对象: `docs\计划\round-01\44-计划-本地收藏komiic打开与提示归属修复.md`（第二轮修订后 513 行 / 72.2KB，最后修改 2026-12-02 02:05）；对照 `45-审查-计划审查-本地收藏komiic打开与提示归属修复.md` 与 `46-复审-计划审查-本地收藏komiic打开与提示归属修复.md`
性质: 轻量终审（只核 46 的 3 条 must-fix 与 1 条 should-fix 是否闭环）；只读；未改 44、未改代码；未跑构建/测试；未 git 写；未派子代理。

结论: **需修复**（MF-1 / MF-3 / should-fix-1 闭环；MF-2 未闭环：§6.3-2a-4 删除范围仍误含通用分支）
是否可交: **否**（仅剩 1 处文本级补丁，修完即可交；方向与 43 五条裁决、45/46 修订方向均未走偏）

---

# 47 · 终审：44 计划修订（对照 45、46 审查）

## 1. 闭环表

| 项 | 判定 | 抽读证据（文件:行号） |
|---|---|---|
| **46-must-fix-1**（SnackBar 回退未除串页 + §8.5 矛盾） | **闭环** | 44 已删根 messenger 回退：§4.1-3 `44:167`「`feedbackContext==null` 时 `_notify` 直接 return、不再回退」；§6.3-2b-2 `44:282-291` `_notify` 仅取 `feedbackContext`、`null` 即 return；§8.5 `44:409` 与 §8.3 `44:407` 已同步为「静默、不回退根 messenger」，与代码无矛盾；§6.3-2b-3 `44:295-298` 两宿主均绑定（`ComicsPageView :1302/:1327` + `_LocalFavoritesFolderState :2081/:2088`）；测试 §7.2-3b `44:381` 补「主 tab 无绑定时 `notify` 不抛断言、不向根 `ScaffoldMessenger` 入队（fake 记录器）」。 |
| **46-must-fix-2**（删除范围误含通用分支 + 允许项矛盾） | **未闭环** | 「允许项 `:194`」矛盾已消除：§4.1-1 `44:148`、§7.1-2 `44:369` 改为「`buildOnlineComicPage` 新增行 `spec.kind ==` 属合法引用、不匹配本 grep；`_buildLocalFavoriteBatchPage` 硬删除」。§4.1-2 `44:160`、§8.7 `44:411` 已改为「删 `:235-244`、保 `:245-246`」。**但 §6.3-2a-4 `44:264` 仍写「连同 `:235-246` 整段 … 一并删除」，把通用分支 `:245-246` 也划入删除**，与 `44:160`/`44:411` 直接矛盾。实读 `lib\pages\favorites\local_favorites.dart:235-244` 为 Komiic 专用分支、`:245-246` 为 `else if (target is FavoriteOpenUnavailable) throw ...` 通用出口。 |
| **46-must-fix-3**（跨库私有 helper 不可编译 / 漏 `:907` / diff 范围） | **闭环** | a) §4.1-3 `44:167`、§6.3-2b-7 `44:311-315` 明确跨库文件（`main_favorites_page.dart:985-990/:1157/:1833-1835`、`network_favorites_page.dart:471`、`favorite_group_actions.dart:522`）**直接调公共 `showOperationFeedback`，不得调文件级私有 `_showLocalFavoriteFeedback`**；实读 `main_favorites_page.dart:39` 为 `import 'local_favorites.dart';`（非 part）。b) `local_favorites.dart:907` 已纳入 P0，§6.3-2b-7 `44:316` 改经 `OpenFavoriteComicHelper.notify(...)` 经 `feedbackContext` 发 Overlay（不用被 pop 的对话框 `ctx`）；实读 `:904-919` 旧代码确为 `ScaffoldMessenger.maybeOf(ctx)`。c) §7.1-3 `44:372` 的 `git diff` 预期范围已含 `network_favorites_page.dart`、`favorite_group_actions.dart`。 |
| **46-should-fix-1**（修订记录位置） | **闭环** | 结构顺序：`## 执行约束`（`44:437`）→ `## 修订记录`（`44:452`）→ `## 执行结果回写`（`44:484`，直至文末 513）。回写区为文末，符合「执行约束 → 修订记录 → 执行结果回写」。 |

## 2. must-fix（1 条）

### must-fix-1｜`44:264` — 删除范围仍误含通用 unavailable 分支，与 §4.1-2/§8.7 自相矛盾

- **问题**：§6.3-2a-4 `44:264` 写「`:239`、`:240` 为对被删函数的调用，连同 `:235-246` 整段 `else if (target is FavoriteOpenUnavailable && comic.type == FavoriteType.komiic)` 一并删除」。`:245-246` 是**通用** `else if (target is FavoriteOpenUnavailable) throw _LocalFavoriteBatchDownloadSkip(target.reason);`，若按「整段删除」执行，hitomi/htManga/copyManga/default 的批量失败文案会从「其来源暂不支持在线打开」错变为 `:250` 的「无法识别此收藏来源」，违反 §7.3-6「其它源行为不变」。这与同文档 §4.1-2 `44:160`、§8.7 `44:411`「保留 `:245-246`」直接冲突。
- **证据**：`44:264` ↔ `44:160`/`44:411` 文本互斥；实读 `lib\pages\favorites\local_favorites.dart:235-244`（Komiic 专用条件+体）、`:245-246`（通用 unavailable 分支）。
- **改法**：将 `44:264` 改为「`:239`/`:240` 为对被删函数的调用，连同 **`:235-244` Komiic 专用分支**一并删除，**保留 `:245-246` 通用 unavailable 分支**」，与 §4.1-2 `44:160`、§8.7 `44:411` 对齐。

## 3. 是否引入新回归

**文本层面会**（尚未落到代码）：若执行 AI 按 `44:264` 现文删 `:235-246` 整段，会误删 `:245-246` 通用分支，使 hitomi/htManga/copyManga/default 的批量失败提示退化，构成对其它源的回归（违反 §7.3-6）。MF-1（两宿主绑定+null 静默+防串页测试）与 MF-3（公共 helper + 补 `:907` + diff 范围）改动经核对未引入新回归。修掉本节 must-fix-1 后无新回归。

## 4. 抽验说明

- 抽读 44 相关段：§4.1（`130-169`）、§6.3（`239-317`）、§7.1/§7.2（`365-385`）、§8.3/§8.5/§8.7/§8.10（`407-414`）、§修订记录（`452-482`）、§执行结果回写（`484-513`）。
- 抽验 46 关键引用与当前 44：`46:167↔44:167`、`46:282-300↔44:282-291`、`46:408↔44:409`（§8.5 行号 1 行漂移，不影响判定）、`46:371↔44:369`、`46:264↔44:264`、`46:481↔44:482`，均一致或可解释漂移。
- 实读代码：`local_favorites.dart:183-198/219-221/235-246/904-919`；`main_favorites_page.dart:39/985-990/1157/1833-1835`；`network_favorites_page.dart:471`；`favorite_group_actions.dart:522`。

> 本终审未跑 flutter/dart/build/test/adb；未改 44、未改任何代码/测试、未 git 写、未派子代理。
