状态: 待计划（调研结论，尚未实施）
类型: 调研
创建时间: 2026-12-20 13:50
最后修改时间: 2026-12-20 14:05
来源/作者: 调研子代理 research-instant-local-favorite（lead 委派）
关联计划: `120-计划-收藏到本地详情全量标签.md`（本反馈的主题母文档，部分完成）；`119-调研-收藏到本地标签缺失与补全.md`；`118-计划-转存本地与在线搜索收藏本地.md`；`116-计划-自定义源接入长按多选与批量下载.md`；`53-计划-操作任务队列悬浮通知.md`；`17-计划-多选下载.md`。
编号说明: 2026-12-20 13:37 核对 `docs/计划/round-01/` 最大编号 120、`121-*` 不存在；本文件取 121（121 未被占用）。
涵盖: ① 用户 2026-12-20 反馈「多选收藏到本地要先等『正在获取作品信息…（0/2）』才弹收藏夹面板」的现状阻塞点与免等待改造（含单条转存）；② 写库后「后台静默补全详情全量 tags」的数据路径（`LocalFolderCopyOutcome` 粒度、`updateComicInfo` null/空/返回 false 语义、通知/封面属主同步代价）；③ 「一次详情请求返回全信息 + 短时内存缓存 + single-flight + 下载准备写缓存」的重复请求治理与「更新信息」由 2 次合为 1 次；④ 候选方案对比、推荐方案、测试影响面、文件清单与文档回写建议。
不含: 不改 lib/test、不提交、不 `git checkout/reset/stash/clean`、不 `dart format`、不 build、不联网、不装依赖；不做旧数据自动迁移；不改在线卡片标签展示、author 口径、下载准备/选章逻辑与面板公共契约的既有行为；不改变 `showLocalFolderCopySheet` 签名与队列/下载/导出行为；不新增依赖、不改 schema/settings。

> 口径：2026-12-20 只读当前工作树（未构建、未跑测试、未联网）。行号均为当时实际读到的行号（工作树有 116/118/120 等未提交改动，实施前请重新 grep）。【事实】= 已读代码可证；【推测】= 由代码路径推出未实测；【未验证】= 无样本/未联网。

# 121 · 调研：收藏到本地免等待 + 后台补全详情 tags + 一次详情全信息缓存复用

## 0. 结论摘要（先读）

1. **用户反馈**：多选 2 项点「收藏到本地」→ 底部 Overlay 提示「正在获取作品信息…（0/2）」→ 详情 tags 拉完才弹「添加到本地收藏」面板。原话：「不是这样就可以了吗，怎么我点添加到收藏按钮时还有提示还让我等一下」。**需求 = 点按钮立即弹面板/走原流程，不再出现任何等待提示；最终本地 tags 仍为详情全量（全源一律，失败/空回退列表 tags）**；旧数据不自动迁移（手动「更新信息」）。
2. **阻塞根因**：120 把 `enrichOnlineFavoriteItemsWithDetailTags` 放在「弹面板前 `await`」：`network_favorites_page.dart:693-700`、`online_search_result_page.dart:1369-1376`、单条 `network_favorites_page.dart:1438-1443`；配套 `_enrichingLocalFavoriteTags` 防重入 + `OperationFeedbackTicket` 进度 + 4 处拦截（§2）。
3. **推荐 = 方案 A**：点「收藏到本地」→ **同步**取选择快照并 `buildOnlineFavoriteItems` → **立即** `showLocalFolderCopySheet(comics: 列表 tags 的 items)` → 面板写库（写的是列表 tags）→ 面板返回 `outcome` 后**不依赖页面**启动后台静默补全 → 对写入关系逐个 `updateComicInfo(folder,target,type,tags: 详情 tags)`。全流程无等待提示；页面退出后补全仍完成。
4. **「写库后补哪些」**：`outcome.results[夹名]!.relations` 每条 = `LocalFavoriteRelationResult(folder,target,type,status,error)`（`local_favorites.dart:543-555`）→ 可精确到 (夹, target, type)。**建议补 `added` 与 `alreadyPresent`（都是可确认存在的本地条目；`alreadyPresent` 的旧条目也获得全量 tags，符合「收藏到本地最终全量」），不补 `failed` 与 `targetFailures`（未写入/整夹失败，无关系结果）**；这是与「旧数据不自动迁移」的边界取舍，见 §8.3（备选：只补 `added`）。
5. **写标签的 API 语义**：`updateComicInfo` 只传 `tags` 时其余字段为 null → **保留原值不清空**；`tags == null || tags.isEmpty` → 不写 tags；与库中相同 → 不写；整个 `sets` 为空 → **返回 false（无变化或记录不存在）**，后台补全**不得把 false 当失败**。**每次返回 true 的 `updateComicInfo` 都会 `_emitAndSync`：`_publishSnapshot`（全夹 count 重算）+ `notifyFoldersChanged`（folders 流）+ `await synchronizeCoverOwnersNow()`（全库封面属主扫描）**（`local_favorite_group_service.dart:1625-1651, 3144-3148`；`cover_owner_bindings.dart:277-311`）。N 条成功 → N 次全库扫描/通知。**建议新增「一次队列写入 + 一次 `_emitAndSync`」的批量 tags 回写 API**（§8.7），退路是逐条 `updateComicInfo`。
6. **「一次详情全信息 + 缓存 + single-flight」列为核心**（用户追加：「我的最初的想法就是，一次获取能全信息，而不是后面又有多的请求，因为有些源是有详情页获取速率的」）：
   - 统一入口（建议新文件 `lib/foundation/online_detail_info.dart`）返回 `OnlineDetailInfo { sourceKey, target, title, author, coverPath, tags, uploader, subTitle, ... }`，`tags` 沿用 120 详情全量口径（`flattenDetailTags`）。
   - 内存缓存 key = `sourceKey.toLowerCase() + '|' + 规范化 target`（内置用 `resolveDetailTargetId`；JS 用 `JsComicIdentity(sourceKey, comicIdOfTarget(target)).target` 统一成 `js:custom_js_<key>:<id>`）；TTL 5 分钟 + 容量上限（建议 128，LRU/插入序淘汰）；**失败/空 tags 不缓存**；single-flight（同 key 进行中 Future 复用）；测试可 `clear()`。
   - **下载准备写缓存（核心）**：`batch_download_entry_resolver.dart` 六源 + JS 都调详情接口（§4），拿到 detail 后同步写缓存（不改任何下载行为/错误路径）；`BatchDownloadSession` 选择即 prepare（`:164-182`，并发 2 `:114`）。
   - **更新信息合并为 1 次**：内置现在 = `loadComicInfo`（1 次）+ `fetchOnlineDetailTags`（1 次）= 2 次（`local_favorites_update.dart:256, 269-273`）；推荐让 6 个 built_in 的 `loadComicInfo` 与 `fetchOnlineDetailTags` 走统一入口/缓存 → 同一 key 第二次 0 请求（总 1 次）；JS 本就 1 次。保持 author 口径与 `Res`/unsupported 语义不变（§8.6）。
   - 请求数只降不升：收藏到本地（未命中 1 次/条 = 现状；命中缓存 0 次）、更新信息（内置 2→1）、下载准备（不变，仍 1 次/条；写缓存 0 网络）。
7. **用户「下载等待不就顺带取详情了吗」的回应**（§13）：**是**——六源 + JS 的批量下载准备每本都调详情接口（`batch_download_entry_resolver.dart:90/106/128/146/159/172/278`），但 ①这份 detail 目前只被 `_chapterPlan`/`_singleWorkPlan` 的 `enqueue` 闭包捕获并交给下载任务，**`BatchDownloadSession.selections` 只暴露 key/title/state/error**（`batch_download_session.dart:138-146`），收藏到本地从不读它 → 仍会另取 1 次；②内置「下载落库 tags」≠「详情全量口径」（EH `toBrief().tags` 带 namespace、NH 只取 Tags 桶；下载口径见 120 §3.2 表），不能直接拿下载记录 tags；**但准备阶段的原始 detail 对象就是同一详情全量口径**（`Gallery.tags` 裸值、`NhentaiComic.tags` 全桶、`JmComicInfo.tags` 全量…），可直接 `flattenDetailTags` → **应把它写进统一缓存让收藏/更新信息复用**。结论不是「已有所以不用取」，而是「已取过 → 写缓存复用（命中 0 请求）+ 未命中后台补 1 次 + 更新信息 2→1」。
8. **可以删的 120 守卫**：两页 `_enrichLocalFavoriteTags` / `_showEnrichTagsProgress` / `_hideEnrichTagsProgress` / `_enrichTagsProgressTicket` / `_enrichingLocalFavoriteTags` 及四处拦截（`_enqueueBatchSelection`、`_exportSelectedFavoritesManifest`、`_copyToLocal`、`_collectSelectedToLocalFavorites` 开头）；`submittedKeys` + `sourceAtSubmit` 的 await 后复核（无 await 前置 → 仅保留点击时快照与既有 `allCompleted && sameSelection` 退出逻辑）；`showLocalFolderCopySheet` 前的 `isSubmitting` 二次守卫可删（无 await 窗口）。**保留**：`_batchDownloadSession.isSubmitting` 入口检查、选择态退出、`skippedReasons` 提示、116/118 的下载/导出/多选逻辑。`OperationFeedbackTicket.update`（120 finalize 新增）可保留（无调用方，属公共基础设施；是否一并清理由计划定）。
9. **测试影响**：`test/online_favorite_tags_enrich_page_test.dart` 18 条全部重写/删除（18 条全围绕阻塞 enrich/进度/ticket/下载并发拦截）；`online_search_local_favorite_test.dart`（10）与 `network_favorites_local_favorite_test.dart`（15）保留 fetcher 注入、按新时序调整约定 2–5 条断言；`local_favorites_update_js_test.dart` 16 条中**内置组 5 条**（:471 起，假 jm 源注册 `loadComicInfo` + `onlineDetailTagsFetcher`）若改走统一入口需重写；`online_detail_tags_test.dart` 31 条在 fetcher 注入绕过缓存时可全保留；`local_folder_copy_sheet_test.dart`（14）/`local_folder_copy_sheet_write_test.dart` 不改；新增「缓存/单飞/写后补全/立即弹面板」测试（§10）。
10. **本轮范围建议**：P0 = 免等待立即弹面板 + 后台写后补全 + 统一详情入口/缓存/单飞（含下载准备写缓存 + 更新信息合并 1 次 + 批量通知若可行）；P1 = 详情页写缓存、JM 下载执行 `_ensureJmEp` 走缓存、下载准备与收藏并发共享 in-flight；P2 = 跨重启持久缓存、面板/详情页其它信息统一、旧数据迁移。

---

## 1. 用户反馈原文与硬约束

### 1.1 原文（2026-12-20）

- 「不是这样就可以了吗，怎么我点添加到收藏按钮时还有提示还让我等一下」（网络收藏多选 2 项点了「收藏到本地」，出现底部 Overlay「正在获取作品信息…（0/2）」）。
- 「可是我们这个下载的等待不就是已经在顺带获取详情了吗。」
- 「当然我的最初的想法就是，一次获取能全信息，而不是后面又有多的请求，因为有些源是有详情页获取速率的。」
- 「毕竟我们获取下载信息时也肯定需要访问详情页的对吧？」

### 1.2 拆成可验收的硬约束

| # | 约束 | 来源/含义 |
|---|---|---|
| C1 | 点「收藏到本地」**立即**弹出收藏夹面板（或立即走原单条对话框）；不得出现任何「正在获取作品信息…」等待提示；面板出现不依赖网络/详情 | 本次反馈 |
| C2 | 最终写入本地的 tags = **详情全量**（全源一律；失败/空回退列表 tags）；旧数据不自动迁移 | 120 用户拍板（保持） |
| C3 | **一次详情请求返回的全信息应被复用**；同一操作链路不对同一 `(sourceKey,target)` 重复请求详情；总请求数 ≤ 现状 | 本次追加（速率） |
| C4 | 不破坏 116/118 多选、批量下载、下载准备、导出、面板写库语义 | 既有回归 |
| C5 | 页面退出/面板关闭后后台补全仍完成；失败静默（写库已成功） | 健壮性 |

---

## 2. 现状：120 的阻塞式时序（已核实）

### 2.1 网络收藏多选 `_collectSelectedToLocalFavorites`（`network_favorites_page.dart:648-762`）

```
点「收藏到本地」
  → isSubmitting/_enriching 早退 (:649-656)
  → selections → _batchSelectedComics 快照 → buildOnlineFavoriteItems (:660-676)
  → items 为空则提示 return (:678-687)
  → sourceAtSubmit = widget.source (:692)
  → await _enrichLocalFavoriteTags(...)  // :693-700 ← 此处阻塞（串行 N 条详情）
      内部 enrichOnlineFavoriteItemsWithDetailTags(..., onProgress: _showEnrichTagsProgress)
      (:573-594 → online_detail_tags.dart:289-337)
      onProgress → _showEnrichTagsProgress(:606-624) → ticket = beginOperationFeedback(...)
  → await 后守卫：mounted / identical(source) / _isSameBatchSelection(submittedKeys) (:701-703)
  → if (isSubmitting) 提示 return (:707-711)
  → await showLocalFolderCopySheet(comics: enriched.items, verb:'添加', multiSelect:true, allowCreateFolder:true, title:'添加到本地收藏') (:715-722)
  → 面板写库完成 pop 返回 outcome
  → allCompleted && sameSelection → _cancelBatchSelection() (:747-750)
  → 汇总提示 showLocalFolderCopyFeedback / _showBatchMessage (:751-761)
```

### 2.2 在线搜索多选 `_collectSelectedToLocalFavorites`（`online_search_result_page.dart:1325-1438`）

同构：`_enrichLocalFavoriteTags` :1250-1271、`_showEnrichTagsProgress` :1283-1301、`_hideEnrichTagsProgress` :1307-1311、`_isSameBatchSelection` :1236-1243、enrich :1369-1376、await 后守卫 :1377-1379、isSubmitting 守卫 :1383-1387、面板 :1391-1398、退出选择态 :1423-1426、汇总 :1427-1437。

### 2.3 网络收藏单条 `_copyToLocal`（`network_favorites_page.dart:1418-1521`）

**注意：单条不是 `showLocalFolderCopySheet`，而是 `showDialog` + `AlertDialog` + 下拉选夹 + `LocalFavoritesManager().addComic(target, item)`**（:1455-1520；写库 :1489-1490；返回 `LocalFavoriteAddStatus` :1487）。120 的 enrich 也在弹对话框前 `await`（:1438-1446），同样会显示进度提示（`_showEnrichTagsProgress` 由 `_enrichLocalFavoriteTags` 统一触发）。**单条也要改**：删 enrich → 立即 `showDialog` → 确认后 `addComic` → 后台补全（`folder` 局部变量即目标夹，:1453-1454、:1483）。

### 2.4 120 配套守卫/拦截清单与去留

| 位置 | 现状 | 改造后 |
|---|---|---|
| `network_favorites_page.dart:259` `_enrichingLocalFavoriteTags`、`:269` `_enrichTagsProgressTicket` | 防重入 + 进度 ticket | **删**（两页） |
| `network_favorites_page.dart:573-594` `_enrichLocalFavoriteTags`；`:606-624` `_showEnrichTagsProgress`；`:630-634` `_hideEnrichTagsProgress` | 阻塞 enrich + Overlay 进度 | **删**（两页） |
| `network_favorites_page.dart:649-656` 收藏入口 isSubmitting/`_enriching` | `_enriching` 提示「正在获取作品信息，请稍候…」 | 只保留 `isSubmitting` 直接 return；删 `_enriching` 提示 |
| `network_favorites_page.dart:707-711` 面板前 `isSubmitting` 二次守卫 | 防 enrich 返回后与下载提交交错 | **可删**（改为同步弹面板，无 await 窗口；保留也无害） |
| `network_favorites_page.dart:529-533` `_enqueueBatchSelection` 拦截 | enrich 期间下载被拦（S3） | **删**（窗口消失） |
| `network_favorites_page.dart:776-780` `_exportSelectedFavoritesManifest` 拦截 | enrich 期间导出被拦（S3） | **删** |
| `network_favorites_page.dart:1419-1424` `_copyToLocal` 拦截 | 同上 | **删** |
| `network_favorites_page.dart:1057-1081` dispose 中 `_hideEnrichTagsProgress()`（:1061） | 撤进度票 | **删** |
| `online_search_result_page.dart:225/235/1250-1271/1283-1301/1307-1311/1213-1217/394` | 同上 | **删**对应段 |
| `submittedKeys` + `sourceAtSubmit` + await 后复核（多选 :660/692/701-703；:1337/1368/1377-1379；单条 :1425-1445） | await 期间选择/源变化则放弃 | **不需要**（无 await 前置；`submittedKeys` 可留作 `sameSelection` 退出判据） |
| `_isSameBatchSelection`（:559-566 / :1236-1243） | 集合相等 | **保留**（用于 `outcome.allCompleted && sameSelection` 退出选择态；可简化注释） |
| `allCompleted && sameSelection` → `_cancelBatchSelection()` / `_clearBatchSelection()` | 退出选择态 | **保留** |
| `skippedReasons` 提示（面板关闭后合进同一条 feedback） | 保留 | **保留** |
| `showLocalFolderCopySheet` 前 `if (_batchDownloadSession.isSubmitting)` | S3 | 可删（同步段）；如需防御可留 |
| `OperationFeedbackTicket.update`（`operation_feedback.dart:27`、`_FeedbackHost.update` :143） | 仅两页 enrich 进度使用 | **保留 API**（`operation_feedback_test.dart` 26 条中 update 用例仍绿）；页面不再调用 → 成无业务调用方。是否清理留给计划，不作为本主题必做 |
| `onlineDetailTagsFetcher` 页面/更新信息注入 seam | 120 测试用 | **保留**（后台补全仍需 fake，避免真联网） |

> 结论：**120 的守卫/进度/拦截全部围绕「await 前置」这一窗口；窗口消失后这些都可删（或保留无害）**。剩下的 `isSubmitting` 入口检查是 118 既有防并发，保留。

---

## 3. 写库 API 与 `LocalFolderCopyOutcome` 粒度（核实）

### 3.1 `LocalFolderCopyOutcome` 是否足以知道「哪些 (folder, target/type) 被写入」

**足够。** `lib/pages/favorites/local_folder_copy_sheet.dart`：

- `LocalFolderCopyOutcome`（:26-118）字段：`targets`（用户勾选的全部目标夹 :56）、**`results: Map<String, LocalFavoriteBatchResult>`（键=目标夹名 :62）**、`targetFailures: Map<String,String>`（整夹异常原因 :69）、`comics`（本次提交的 `FavoriteItem` 列表 :72）、`selectedOnly`（:75）。getters：`addedRelations/alreadyPresentRelations/failedRelations/allCompleted`（:78-101）。
- 写入模式 `results` 来自数据层 `LocalFavoriteBatchResult.relations`（`local_favorites.dart:557-596`）；每条 `LocalFavoriteRelationResult`（:543-555）含 **`folder`、`target`、`type`（`FavoriteType`）、`status`（`added/alreadyPresent/failed`）、`error`**。
  → 后台补全可按 `outcome.results.values.expand((r) => r.relations)` 取到精确的 `(folder, target, type.key)`，并结合 `status` 过滤。`targetFailures` 的夹**没有关系级结果**（整夹异常/创建失败）→ 不补。
- 多夹写入：`multiSelect:true` 时 `_submitMultiWrite`（:869-947）逐夹串行 `addComicsToFolders([target], comics)`（:908-919）→ `results[target] = result`（:920）；某夹抛异常 → `failures[target]`（:921-923）；最终 `LocalFolderCopyOutcome.multi(targets, results, targetFailures, comics)`（:931-938）。单夹 `_submitSingleWrite`（:805-859）→ `LocalFolderCopyOutcome.single(...)`（:845-851）。
- 面板返回时**写入已完成**（:182-184 注释；`addComicsToFolders` 是持久完成 Future，:843-844）；`pop` 之前若 `!mounted` 直接 return（:842、:930）——所以客户端 State 被销毁时面板不返回 outcome（写库可能已成功但无结果）；正常路径能拿到。
- `outcome.comics` 是**传入的 items 快照**（`_resolveComics` = `widget.comics ?? getAllComics`，:643-644）——改造后传「列表 tags 的 items」，不能拿它当详情 tags 来源；它只用于对照/失败数。

### 3.2 `addComicsToFolders` 语义（`local_favorites_comics.dart:125-138` → `local_favorite_group_service.dart:1730-1753`）

- 数据层 `addComicsToFoldersWithoutNotification`（`local_favorites_comics.dart:141-192`）：先按 `(target, canonicalIdentity(type))` 去重（:148-158）；逐夹逐条 `addComicWithoutNotification`（:174）→ 已存在返回 `alreadyPresent`（:117-118），新增插入返回 `added`（:120-121），异常 `failed`（:175-178）；每条结果 `LocalFavoriteRelationResult(folder, item.target, item.type, status, error: error)`（:179-181）；每 32 条 `onProgress` + 让出 1ms（:182-185）。
- `addComicsToFoldersAsync`（:1730-1753）在 `_runStructural` 队列内；`result.addedRelations > 0 || result.createdFolders.isNotEmpty` → `await _emitAndSync(manager)`（:1746-1750）→ 发布快照 + notifyFoldersChanged + 同步封面属主。
- **重要**：`alreadyPresent` 条目不更新既有行的 tags。要让已存在的旧条目获得详情全量 tags，必须写后 `updateComicInfo`（本调研推荐对 `alreadyPresent` 也补，见 §8.3）。
- 新建夹：面板 `_ensurePendingFolders`（sheet:728-753）提交前 `_manager.createFolder(...)`；失败进 `creationFailures` → `targetFailures` → 无 result（:890-906）。
- **对「已存在的旧条目」是否补**：`added` 只覆盖本次真正新增的关系（`local_favorites.dart:571-576`）。用户 120 口径「旧数据不自动迁移」指不扫描全库迁移；本反馈「收藏到本地最终全量」在**用户主动对这一批执行收藏**的范围内补 `alreadyPresent` 不违背该约束（建议写入计划并让用户确认）。

### 3.3 `updateComicInfo` 语义（只传 tags 是否安全）

`local_favorites_comics.dart:278-358` → `local_favorite_group_service.dart:1625-1651`：

- 签名：`Future<bool> updateComicInfo(String folder, String target, int type, {String? name, String? author, List<String>? tags, String? coverPath})`（:278-295）。
- `updateComicInfoWithoutNotification`（:298-358）：
  - `where target == ? and type in (typeKeys)`（:315-319、:352-356）——**按 (folder, target, type) 定位**；`type` 传 `comic.type.key`（关系里的 `LocalFavoriteRelationResult.type.key`）。
  - `nextName = name?.trim()`，**只有非 null 且非空且与当前不同才 `sets.add('name = ?')`**（:324-330）；author 同（:331-337）；**`nextTags = tags == null || tags.isEmpty ? null : tags.join(',')`，只有非 null 且与当前不同才写**（:338-342）；coverPath 同（:343-349）。
  - `sets.isEmpty` → **`return false`**（:350）；有变化 → 执行 `UPDATE` → 返回 true（:352-357）。
  - 所以 **`tags` 传 null/空 → 保留原值；只传 tags → name/author/cover 不受影响**（没写 → 不变）。
  - **返回 false = 无变化或记录不存在（找不到行，:320）** → 后台补全不能当失败；无变化说明库里已是同样 tags（或记录已被删）。
  - `_emitAndSync`（服务 :1645-1648→:3144-3148）：`_publishSnapshot()`（:3838-3904，遍历可见夹 `manager.count(folder)`）、`manager.notifyFoldersChanged()`（`local_favorites_query.dart:29` → `_emitFolders` :18-23：`_synchronizeCoverOwners()` + `_favoritedTargetsDirty = true` + `_foldersController.add(...)`）、`await manager.synchronizeCoverOwnersNow()`（`local_favorites.dart:819-829` → `synchronizeFavoriteCoverOwners` `cover_owner_bindings.dart:277-311`：**扫描全部收藏夹表全部行** → `_publish`）。
  - **通知代价**：N 条成功 update = N 次 `_publishSnapshot` + N 次 folders 流事件 + N 次全库属主扫描（`_capture`/`_publish` 逐表 `SELECT target,type`）。收听 `allFoldersStream` 的还有 `comic_tile.dart:636`（StreamBuilder）、`local_comic_detail_page.dart:925`、`download_page_logic_view.dart:110`；`main_favorites_page.dart:506-508 → _handleFoldersChanged :546-559`（`_isRemoteView` 时 return；本地视图会 `setState` + `_applyFolders :1501-1546` → `_selectedComics.clear()` + `_contentVersion++`）。**当前网络收藏视图 `_isRemoteView=true` 时不会因 folders 流重载当前页**，但 N 次流事件仍触发其它监听者 rebuild。→ **建议批量合并一次 emit（§8.7）**。

### 3.4 单条转存的 `addComic`（`local_favorites_comics.dart:92-97` → `local_favorite_group_service.dart:1594-1609`）

`Future<LocalFavoriteAddStatus> addComic(String folder, FavoriteItem comic)`：added → `_emitAndSync`（:1604-1606）；alreadyPresent/failed 不 emit（failed 实际由 `addComicWithoutNotification` 抛异常 → 外层 catch，流程里 `_copyToLocal` 用 `try/catch` `status = failed`，:1491-1493）。写后补全目标 = `(folder, target: item.target, type: item.type.key)`；`status != failed` 时补。

---

## 4. 下载准备「顺带取的详情」：逐源与时序（已核实）

### 4.1 六源 + JS 在「多选勾选时」就拿详情

`lib/pages/online_common/batch_download_entry_resolver.dart`：
- `prepareOnlineBatchDownloadPlan`（:50-203）按 `source.key` 分支：picacg `getComicInfo`（:90）、jm `getComicInfo`（:106）、komiic `getComicInfo`（:128）、ehentai `getGalleryInfo`（:146）、nhentai `getComicInfo`（:159）、pixiv `getComicInfo`（:172）、默认分支声明式 `runtime.detail`（:189）。
- JS：`_prepareJsBatchDownloadPlan`（:250-303）→ `runtime.detail(comic.id)`（:278）→ `enqueueJsSource(runtime, detail, ...)`（:299-300）。
- 这些 detail 正是「收藏到本地详情 tags」的同一来源（§5）：picacg/JM/Komiic `XxxComicInfo.tags`、EH `Gallery.tags`（分桶裸值）、NH `NhentaiComic.tags`（全桶）、Pixiv `PixivComicInfo.tags`、`JsComicDetail.tags` → 可直接 `flattenDetailTags(sourceKey, detail.tags)`。
- `prepareOnlineBatchDownloadPlan` 在**选择（select）时**立即启动：`network_favorites_page.dart:436-503`（`_batchDownloadSession.select(..., prepare: ...)`，:463-480 调 `prepareOnlineBatchDownloadPlan`）；`online_search_result_page.dart:1141-1201`（:1170-1181）。`BatchDownloadSession.select`（`batch_download_session.dart:164-182`）→ `_queuePreparation` + `_pumpPreparations`；`preparationConcurrency = 2`（:114；`_pumpPreparations` :359-372）；`_runPreparation`（:374-399）调 `item.prepare!(isCurrent)`。
- 因此「下载的等待」= 用户勾选后就开始的 `prepare`（`BatchDownloadSession.isPreparing` :127-128）；UI：`batch_download_controls.dart:86-92` `'正在准备下载…'`（rootOverlay ticket）；`isSubmitting` → `'正在提交下载…'`（:74-82）；另外操作队列/`BatchDownloadOperationQueueBinding` 逐条投影（53 号）；`_enqueueBatchSelection`（network :526-556 / search :1210-1224）在点「下载」时 `enqueueAll`（`batch_download_session.dart:276-352`）会 `await item.preparationCompletion?.future`（:287-289）等准备完成，再 `plan.selectForEnqueue` → `entry.enqueue()`（:296-341）。**若准备已完成，点「下载」不重新取详情**。
- 其它调用 `prepareOnlineBatchDownloadPlan` 的页面：探索页 :334、探索结果 :551、本地搜索 :943、本地收藏 :1791-1804（同样受益于「写缓存」）。

### 4.2 detail 对象去哪了（可复用性）

- `_chapterPlan`（:347-442）/ `_singleWorkPlan`（:332-345）把 detail 捕获进 `enqueue` 闭包（如 `(indexes) => OnlineDownloadManager.instance.enqueueJm(detail, ...)` :124-125；`() => ...enqueueEhentaiForBatch(detail)` :155-156；JS :299-300）。`BatchDownloadPlan.selectForEnqueue` 也捕获 detail。
- `BatchDownloadSession`：`_items[key].plan` 保留 `plan`（`batch_download_session.dart:102`）；**对外 `selections` 只有 `key/title/state/error`（:138-146）、`entries` 只有 `BatchDownloadEntry(key,title,enqueue)`（:8-18、:134-136）** → **页面拿不到 detail**；需要新增出口或（推荐）在 resolver 拿到 detail 时直接写统一缓存，无需改 `BatchDownloadSession` 公共 API。
- 入队后：`OnlineDownloadTask` 保存各源 detail（字段 :236-241：`_comic/_jmInfo/_gallery/_nhentaiComic/_pixivInfo/_komiicInfo`；getters :251-264；JS `_jsDetail` :137、`jsDetail` :159）。`OnlineDownloadManager.instance.tasks` 公开（:891）→ 理论上可从入队任务读 tags；但 `_jmInfo` 无公开 getter（:237 私有；grep 无 `jmInfo` getter），且队列 JSON 重启恢复后细节字段有损（见 4.2.1），**不如缓存直接**。
- 队列 JSON 是否保留 tags（`_saveQueueNow` :4570-4683）：JS `'detail': _jsDetailToQueueJson(t.jsDetail)`（:4611；实现 :5283-5293 含 `'tags': detail.tags`，恢复 :5295-5321）；JM `'jmJson': _jmComicInfoToQueueJson`（:4619；:5323-5335 含 tags）；EH `'galleryJson': t._gallery!.toJson()`（:4629；`Gallery.toJson` `eh_models.dart:85-96` 含 `'tags': tags`）；NH `'nhentaiJson': toMap()`（:4647；`models.dart:86-94` 含 tags Map）；Pixiv `'pixivJson'`（:4657；:5376-5385 含 tags）；Komiic `'komiicJson'`（:4670；:5411-5426 含 tags）；Picacg `'comicJson': toQueueJson()`（:4678；`models.dart:165-171` 含 tags）。→ 已入队任务的 detail（含 tags）跨重启仍在；但读取需要按源分支取 getter（JM 无公开 getter、Picacg `comic` 有 getter）。**「缓存写一次、各处读同一 DTO」更简单且一致**；从 task 反查仅作为可选后备，不推荐本轮做。
- `_enqueueChapters`/`_enqueueSingleGallery`/`_enqueueJs` 等不再取详情（只有 `enqueueJsSource` 会 `imageConfig` 取封面头，:2040-2055——不是详情）。

### 4.3 下载执行时会再取详情吗

- 在 `lib/foundation/online_download_manager.dart` 全文件 `getComicInfo(` 只有 1 处：**`_ensureJmEp` :6538 `JmNetwork().getComicInfo(jmComicId!)`**（`_jmChapterLoader == null` 时；:6527-6565；本地缺页修复 `_refetchJmPage` :6458 也会调 `_ensureJmEp`）。即 **JM 从「下载准备」到「下载执行（取章节 id）会再取 1 次 getComicInfo」**；有注入 `_jmChapterLoader` 时走注入。
- 其它内置源下载执行路径未发现再次调 `getComicInfo/getGalleryInfo`（grep 只有 :6538）；JS 下载执行走 `comic.loadEp`（不是 `detail`）。EH/NH/Pixiv/Komiic/Picacg 取消/重试时是否重新读取详情未逐一验证（【未验证】）。
- `_ensureJmEp` 可后续改为走统一详情入口/缓存（命中则 0 次；未命中 1 次，与现状同）——列 P1；它拿到 `infoRes.data`（JmComicInfo）也可补写缓存。

### 4.4 小结

| 阶段 | 是否取详情 | 备注 |
|---|---|---|
| 勾选（select → prepare） | 是（六源+JS+声明式）1 次/本 | 并发 2；用户感知「下载准备等待」 |
| 点下载（enqueueAll） | 否（等 prepare 完成；用闭包里的 detail enqueue） | 准备已完成则 0 次 |
| 下载执行 | JM 可能再 1 次（`_ensureJmEp`）；其它未发现 | 后续可走缓存 |
| 收藏到本地（现状 120） | 是 1 次/条（`fetchOnlineDetailTags`，另起） | **未复用下载准备**；本次要改为命中缓存 0 次/未命中 1 次 |
| 更新信息（现状） | 内置 2 次（loadComicInfo + fetch tags）、JS 1 次 | 本次合并 1 次 |
| 详情页 | 1 次/次进入 | P1：可写缓存 |

---

## 5. 一次详情请求返回哪些「全信息」（逐源字段，已核实）

来源类字段（只列与本地收藏/展示相关；完整字段见行号）：

| 源 | 详情类（位置） | 关键字段 | 写「本地收藏可写字段」的映射（沿用现行口径） |
|---|---|---|---|
| picacg | `PicacgComicItem`（`lib/network/picacg_network/models.dart:83-131`；继承 Brief） | id,title,author,path(封面),tags,categories,creator,detailDescription,chineseTeam,comments,isLiked,isFavourite,epsCount,pagesCount,updatedAt,eps,recommendation | title；author=`author`；cover=`cover`；tags=`tags`；另 categories |
| jm | `JmComicInfo`（`jm_models.dart:51-103`） | id,title,authors,description,likes,views,comments,`tags`,works,actors,series,epNames,isFavourite,isLiked,coverUrl,relatedComics,categoryTags(列表口径) | title；author=`authors.join(', ')`；cover=`coverUrl`；tags=`tags`（**全量**，非 `categoryTags`） |
| ehentai | `Gallery`（`eh_models.dart:13-61`） | title,subTitle,type,time,uploader,stars,rating,coverPath,`tags`(Map<String,List<String>>),comments,auth,favorite,link,maxPage,pageSize,thumbnails,ext,width | title；author=`resolveEhAuthorsFromFlatTags(toBrief().tags).join(', ')`（Artist 命名空间，**不是 uploader**）；cover=`coverPath`；tags=`tags` 各桶值拍平（**裸标签**；`toBrief().tags` 才带 namespace，下载口径） |
| nhentai | `NhentaiComic`（`nhentai_network/models.dart:71-122`） | id,title,subTitle,cover,`tags`(Map<String,List<String>>),favorite,thumbnails,recommendations,token | title；author=`resolveNhentaiAuthors(tags).join(', ')`（Artists 桶）；cover=`cover`；tags=**全桶**拍平（下载只取 Tags 桶） |
| komiic | `KomiicComicInfo`（`komiic_models.dart:100-140+`） | id,title,coverUrl,authors,tags,description,status,year,updateTime,views,monthViews,favoriteCount,chapters,recommendations | title；author=`authors.join(', ')`；cover=`coverUrl`；tags=`tags` |
| pixiv | `PixivComicInfo`（`pixiv_models.dart:261-320+`） | id,title,author,authorId,coverUrl,tags,description,pageCount,illustType,likeCount,viewCount,width,height,isOriginal,createDate,uploadDate,userId,bookmark… | title；author=`author`；cover=`coverUrl`；tags=`tags`（注释：已翻译优先+去重） |
| JS | `JsComicDetail`（`comic_source/js_source/models.dart:86-139`） | id,title,subTitle,cover,description,tags,tagCategories,chapters,chapterGroups,maxPage,likesCount,commentCount,uploader,updateTime,uploadTime,stars,thumbnails,recommendation | title；author=`(uploader ?? subTitle).trim()`（120 既有 JS 更新信息口径）；cover=`cover`；tags=`tags`（`jsDetailFromMap` 已拍平） |
| 声明式 | `DeclarativeDetail`（`declarative/runtime.dart:17`） | — | **不支持收藏到本地**（`buildOnlineFavoriteItem`）；不纳入缓存 |

- **author 口径不能变**：逐源与现有 `built_in/*.dart` 的 `loadComicInfo`（jm :94-115；nhentai :118-142；ehentai :280-304；picacg :22-39；komiic :139-151；pixiv :141-157）及 `local_favorites_update.dart:205`（JS）一致。合并统一入口时必须逐字保留这些表达式（`resolveEhAuthorsFromFlatTags` / `resolveNhentaiAuthors` / `authors.join(', ')` / `(uploader ?? subTitle)`）。
- **「全信息」DTO 的建议范围**：`title/author/coverPath/tags/uploader/subTitle`（本地收藏写回所需 + JS 上传者展示）。**不纳入** chapters/thumbnails/description/comments —— 下载仍要原始 detail 对象（`enqueueXxx(detail)` 需 chapters 等），DTO 不能替代；「全信息」= 收藏/更新信息所需全字段，不是下载/详情页的全量展示数据。
- `FavoriteData.loadComicInfo` 的返回 `FavoriteInfoPatch`（`favorite_data.dart:22-55`）只有 name/author/tags/coverPath；`NetworkComicInfoLoader` 定义 :15-16；`loadComicInfo` 字段 :85。**全库只有 `local_favorites_update.dart:251` 使用 `loadComicInfo`**（grep 核对），其余是定义/注释 → 合并改造的波及面集中在 6 个 built_in + 更新函数。

---

## 6. 同一详情重复请求点清单（已核实，2026-12-20）

| 链路 | 现状请求数（同一作品） | 证据 | 改造后 |
|---|---|---|---|
| 收藏到本地（多选 N 条 / 单条） | N 次（每条 1 次 `fetchOnlineDetailTags`） | `online_detail_tags.dart:163-183` → `:195-223` → 各 Network（:230-250）；调用点 `network_favorites_page.dart:693-700, 1438-1443`、`online_search_result_page.dart:1369-1376` | 未命中缓存仍 1 次/条（后台）；**命中 0 次** |
| 更新信息（内置） | **2 次**：`loadComicInfo`（`local_favorites_update.dart:256` → built_in → 网络 1 次）+ `fetchOnlineDetailTags`（:269-273 → 网络 1 次） | `local_favorites_update.dart:249-307`；120 G4 S4 已记录未修 | **1 次**（统一入口/缓存；第二次命中 0 次） |
| 更新信息（JS） | 1 次 `runtime.detail`（`local_favorites_update.dart:192-200`） | 同 | 1 次（并把 detail 写入缓存） |
| 下载准备（勾选即 prepare） | 1 次/本（六源 + JS + 声明式） | `batch_download_entry_resolver.dart:90/106/128/146/159/172/189/278`；`batch_download_session.dart:164-182, 114` | 不变（仍 1 次），**写缓存** |
| 下载执行 JM | 可能再 1 次 `getComicInfo` | `online_download_manager.dart:6538`（`_ensureJmEp` :6527-6565） | P1：可命中缓存（0 次） |
| 详情页进入 | 1 次/页 | `jm_comic_page_v2.dart:41`；`eh_comic_page_v2.dart:112`；`nhentai_comic_page_v2.dart:55`；`picacg_comic_page_v2.dart:40`；`komiic_comic_page_v2.dart:52`；`pixiv_comic_page_v2.dart:89`；`js_comic_page.dart:98` | P1：可写缓存 |
| 一次操作链重复示例 | 「先勾选（准备 1 次）→ 收藏到本地（再 1 次）」= **2 次**；「先更新信息（内置 2 次）→ 收藏（1 次）」= 3 次；「详情页 1 次 → 收藏 1 次」= 2 次；「JM 准备 1 次 → 下载执行 1 次 → 收藏 1 次」= 3 次 | 上 | 下载准备写缓存 + 统一缓存后：勾选→收藏 = 1 次（准备写缓存，收藏 0）；更新→收藏 = 1 次（更新 1，收藏 0）；JM 准备→执行→收藏 = 1（若 `_ensureJmEp` 接缓存）～2 次；详情页→收藏 = 2 次（详情页不写缓存，P1） |

- **不存在「下载不取详情」的源**：六源 + JS 准备全取详情（`batch_download_entry_resolver.dart` 全分支）；声明式也取（不涉及收藏）。
- **无批量详情接口**：N 条 = N 次（单飞只合并同 key 并发；收藏里同一 target 多夹只取一次；`enrichOnlineFavoriteItemsWithDetailTags` 已按 target 缓存 `fetchedByTarget` :298/310-318）。

---

## 7. 候选方案对比

| 方案 | 描述 | 评估 |
|---|---|---|
| **A（推荐）** | 点「收藏到本地」→ 同步取选择快照 → **立即** `showLocalFolderCopySheet(comics: 列表 tags 的 items)` → 写库（列表 tags）→ 返回 `outcome` 后 **不依赖页面** 后台静默补全（未命中缓存才 fetch 1 次/条）→ 对写入关系 `updateComicInfo(tags: 详情 tags)` | 满足 C1（零等待）、C2（最终全量）、C3（缓存复用）；无新阻塞；失败静默；后台可跨页面销毁。**推荐** |
| B | 并行启动 enrich 与弹面板；用户确认时若 enrich 已完成用 enriched items，否则先写列表 tags 再补 | 表面零等待，但「写库内容取决于网络返回时机」→ 同一操作结果不确定（有时 show 详情 tags、有时列表 tags + 后台补），测试/心智都复杂；且 enrich 并行会与后续下载准备重复请求（未缓存时）→ 仍要 A 的后台补全兜底。**不推荐（A 已覆盖）** |
| C | 面板接受「写库前 await 一个 Future」钩子 | 点确认仍会等（用户不满的本质未解）→ **不推荐**（违反 C1） |
| D | 放弃详情 tags 只写列表 tags | 违反 120 用户拍板 → **不做** |
| C1 补充：**缓存 + single-flight + 下载准备写缓存** | 与 A 正交，需同时做（C3） | 见 §8.4-8.6 |
| 纯「写后补全」不做缓存 | A 的最小版 | 满足 C1/C2，但 C3 未满足（下载准备/更新信息仍重复请求）→ 不够 |

**写后补全要点**（方案 A 的实现约定）：
- **不依赖 BuildContext/mounted**：后台函数在 `lib/foundation/online_detail_tags.dart`（或新 `online_detail_backfill.dart`）；调用方在 `showLocalFolderCopySheet` 返回且 `outcome != null` 后立即 `unawaited(...)`，**放在 `if (!mounted) return;` 之前**（`network_favorites_page.dart:730` / `online_search_result_page.dart:1406` 的 mounted 判断之前）——否则用户关面板瞬间离页会丢补全。单条：在 `addComic` 返回后、`:1494` 的 `if (!parentCtx.mounted) return;` 之前启动。
- 后台补全不改 `items`/`outcome.comics` 的 `tags`（已写库的列表 tags 与内存不混）；只按 `(folder,target,typeKey)` 写库。
- 失败回退：写库已是列表 tags；补全 fetch null/空 → 不写、不提示（可 `Log.warning`）。**不显示「正在获取作品信息」/不显示失败提示**（「静默」）；完成也不弹提示（用户已收到「已添加 N 本…」结果反馈，见 `showLocalFolderCopyFeedback` :320-334）。
- 取消/重复：无「取消」概念（用户关面板=未写库=不补）；重复点击 / 多次收藏 → 每次 `updateComicInfo` 幂等（同 tags → false）。

---

## 8. 推荐方案细则

### 8.1 主时序（多选）

```
用户点「收藏到本地」
  ├─ if (_batchDownloadSession.isSubmitting) return;        // 保留（118 并发保护）
  ├─ selections = _batchDownloadSession.selections            // 同步快照
  ├─ comics = _batchSelectedComics[...]；buildOnlineFavoriteItems(...)
  ├─ items.isEmpty → 提示 skipped 原因 return（既有）
  ├─ final itemsForSheet = items;                             // 列表 tags（不再 enrich）
  ├─ final outcome = await showLocalFolderCopySheet(comics: itemsForSheet, verb:'添加', multiSelect:true, allowCreateFolder:true, title:'添加到本地收藏')
  │      // 立即弹出，无任何 await 前置
  ├─ if (outcome != null) unawaited(backfillLocalFavoriteDetailTags(
  │       sourceKey: sourceAtSubmit.key, entries: 从 outcome 提取, fetcher: widget.onlineDetailTagsFetcher))
  │      // ★ 在 if (!mounted) return 之前；不依赖页面
  ├─ if (!mounted) return;
  ├─ 既有 skippedText / outcome==null 取消提示 / allCompleted&&sameSelection 退出 / 汇总提示
```

- `sourceAtSubmit`（`widget.source` / `_source`）在点击时取得，用于后台函数（记录 `sourceKey`）。不再需要 `identical(source)` 的 await 后复核。
- `outcome == null`（取消）→ 不补（未写库，符合「写库成功的才补」）。
- 面板本身 `_LocalFolderCopySheetState` 的写库进度/失败重试/新建夹/多夹/跳过**全部不变**（面板 `_submit` :786-802、`_submitMultiWrite` :869-947）。面板要求的 `comics` 是 `List<FavoriteItem>?`，写入的 `tags` 来自 item.tags（写库：`_insertComic` `local_favorites_comics.dart:8-30`，`comic.tags.join(',')` :24）。
- 即时性：`buildOnlineFavoriteItems`（`online_comic_favorite_item.dart:56-107`）是同步纯函数，`selections` 快照同步 → 面板 `showModalBottomSheet` 同帧发起（`:216-234`）。测试断言：点「收藏到本地」后 `pump()` 一帧即见面板（即使 fetcher 永不完成）。

### 8.2 写后补全 helper（建议放在 `online_detail_tags.dart` 或新文件）

```dart
/// 一条已写入的本地收藏关系（folder + target + FavoriteType.key）。
class LocalFavoriteTagBackfillTarget {
  const LocalFavoriteTagBackfillTarget({required this.folder, required this.target, required this.typeKey});
  final String folder; final String target; final int typeKey;
}

/// 写库后后台补全详情 tags（不依赖 BuildContext/State；失败静默；同 target 只取一次）。
Future<LocalFavoriteDetailTagBackfillReport> backfillLocalFavoriteDetailTags({
  required String sourceKey,
  required List<LocalFavoriteTagBackfillTarget> entries,
  OnlineDetailTagsFetcher? fetcher,        // 沿用 120 seam（测试 fake）
}) async { ... }
```

- 从 `outcome` 提取：`for (final r in outcome.results.values.expand((e) => e.relations)) if (r.status == added || r.status == alreadyPresent) LocalFavoriteTagBackfillTarget(folder: r.folder, target: r.target, typeKey: r.type.key)`。
- 去重：按 `target` 取详情（同一 target 多夹只 fetch 一次），对每个 `(folder,target,typeKey)` 调用 `updateComicInfo(folder,target,typeKey,tags: detailTags)`（或批量 API，§8.7）。
- 仅当 `detailTags` 非空（详情成功）才写；失败/空 → 跳过并记录（列表 tags 已在库）。
- `updateComicInfo` 返回 false → 记为 `noChange`（不是失败）；true → `updated`；抛异常 → `failed`（继续下一条，不打断）。
- 可选 `onProgress`（不用于 UI）；**不弹任何提示**；日志 `LogManager` 记录计数（可查）。
- 串行 + `await Future<void>.delayed(Duration.zero)`（同 `enrich` 先例），每条开始前不强依赖取消（后台任务不应被页面销毁取消；是否允许 `isCancelled` 由调用方决定——建议不传）。
- 单条 `_copyToLocal`：`addComic` 返回 `status != failed` 时 → `entries: [LocalFavoriteTagBackfillTarget(folder: folder!, target: item.target, typeKey: item.type.key)]`，后台补全同样走它；`alreadyPresent` 也补（建议）。
- 返回值 `LocalFavoriteDetailTagBackfillReport { total, updated, noChange, failed, skippedNoDetail }`（可选）。

### 8.3 补哪些关系（`added` / `alreadyPresent` / `failed`）

| status | 含义 | 是否补 | 理由 |
|---|---|---|---|
| `added` | 本次新增行 | **补** | 用户刚写入的条目；写的是列表 tags，需详情全量 |
| `alreadyPresent` | 目标夹里已有（本次未动行） | **建议补**（备选：只补 added） | 用户主动对这一批点了「收藏到本地」（含已存在的夹）；「最终本地全量 tags」；`updateComicInfo` 同 tags → false 无副作用。**但**它与「旧数据不自动迁移」有张力：这是用户主动操作范围（不是启动/浏览时全库迁移），建议写入计划并经用户确认 |
| `failed` | 单条写入失败 | **不补** | 未写入；以后重试成功时再走 added |
| `targetFailures`（整夹异常/建夹失败） | 无 `relations` | **不补** | 没写成功，无关系结果可定位 |
| `outcome.selectedOnly == true` | 只选目标（更新信息用） | 不涉及 | 收藏到本地不用此模式 |

- 「`comics` 里被跳过/未写入的」不会出现在 `relations` → 天然不补。
- 若用户只勾了一个空夹？`_canSubmit` 要求 `_sourceCount > 0`（sheet:779-783），空 comics 会提前 return（:880-886）→ 无 outcome。

### 8.4 统一详情入口 + 缓存 + single-flight（`foundation/online_detail_info.dart`，建议新文件）

```dart
class OnlineDetailInfo {
  final String sourceKey; final String target;   // 规范化后的 cache target
  final String? title; final String? author; final String? coverPath;
  final List<String> tags;                        // 120 详情全量口径（flatten 后）
  final String? uploader; final String? subTitle;
  final DateTime fetchedAt;
}
typedef OnlineDetailInfoFetcher = Future<OnlineDetailInfo?> Function(String sourceKey, String target);

String? onlineDetailCacheTarget(String sourceKey, String target);
  // 内置：resolveDetailTargetId(sourceKey, target)；JS：JsComicIdentity(sourceKey, JsComicIdentity.comicIdOfTarget(target)).target（统一成 js:custom_js_<key>:<id>）
Future<OnlineDetailInfo?> fetchOnlineDetailInfo({required String sourceKey, required String target,
  OnlineDetailTagsFetcher? tagsFetcher, OnlineDetailInfoFetcher? infoFetcher, bool useCache = true});
void putOnlineDetailInfo(OnlineDetailInfo info);   // 写缓存（下载准备/详情页/更新信息成功后）
@visibleForTesting void clearOnlineDetailInfoCache(); @visibleForTesting int get onlineDetailInfoCacheSize;
```

- **key 规范**：`sourceKey.trim().toLowerCase() + '|' + 规范化 target`。内置用 `resolveDetailTargetId`（`online_detail_tags.dart:136-152`，与 `loadComicInfo` 同口径：jm/nhentai 提取数字、pixiv extract、EH normalize、picacg/komiic 原样）；**JS 必须统一**：收藏 target 是 `js:custom_js_<key>:<id>`（`js_comic_identity.dart:13`），下载准备的 `comic.id` 是裸 id（:278）→ 存/取时都用 `JsComicIdentity(sourceKey, comicIdOfTarget(target)).target`，否则 `jm123` / `123` 或 JS 包装/裸 id 会出现双 key 重复请求。
- **缓存**：进程内 `LinkedHashMap<String, _Entry>`；TTL 5 分钟（建议；税额由计划定）、容量上限 128（按插入序/最近使用淘汰）；`put` 覆盖并刷新时间；**失败/空 tags 不缓存**（`null` 与 `tags.isEmpty` 都不写入；避免空结果挡后续成功）；不落盘（重启清空）；无主动失效（TTL）。
- **single-flight**：`Map<String, Future<OnlineDetailInfo?>> _inFlight`；同 key 并发 fetch 复用同一 Future；完成/失败后移除；**单飞 Future 不因单个等待方超时/取消而取消**（`Future.timeout` 只对等待方）；超时仍 `15s`（沿用 `online_detail_tags.dart:47`），失败返回 null 且不缓存。
- **兼容 120**：`fetchOnlineDetailTags`（:163-183）改为委托 `fetchOnlineDetailInfo`，返回 `info?.tags`；`flattenDetailTags`/`resolveDetailTargetId`/`enrichOnlineFavoriteItemsWithDetailTags` 保持签名与测试语义。**当 `fetcher != null`（测试注入）时走原直通路径（不读写缓存）** → `online_detail_tags_test.dart` 31 条与页面测试 fake 语义不变。
- **测试 seam**：给缓存/单飞测试一个 `infoFetcher`（或 `put` + `infoFetcher` 计数）注入，不真联网；测试 `setUp` 调 `clearOnlineDetailInfoCache()`；提供 `@visibleForTesting` 的时钟/`Duration now` 或 `useCache:false` 以便 TTL 测试。
- **「更新信息」一次请求**（§8.6）与 **收藏后台补全** 均走 `fetchOnlineDetailInfo`（取 `.tags`）；**下载准备**把详情 `put` 进缓存。
- **缓存写入点**：`fetchOnlineDetailInfo` 成功后 `put`；下载准备成功后 `put`；更新信息（JS/内置）成功后 `put`；详情页（P1）。
- **缓存 DTO 映射**：`onlineDetailInfoFromJm(JmComicInfo)` 等（author/cover/tags 口径见 §5）；tags 用 `flattenDetailTags(sourceKey, raw)`（EH 去 namespace 兜底、NH 全桶、其它原样）；**不 sanitize**（收藏原样；更新信息沿用 `sanitizeFavoriteTags` 由调用方做）。
- **风险**：全局缓存导致测试串扰（用 `clear`）；TTL 内「更新信息」可能写回 5 分钟内的旧详情（可接受，可加 `useCache:false` 强制刷新）；缓存是「详情成功非空」才存（与 120「失败/空回退列表 tags」一致）。
- **放哪**：新文件 `lib/foundation/online_detail_info.dart`（DTO + 缓存 + 单飞 + 逐源映射）；`online_detail_tags.dart` 保留 `flattenDetailTags`/`resolveDetailTargetId`/`fetchOnlineDetailTags`/`enrich` 并对接它（或把分派迁入新文件后 re-export，避免循环 import：`online_detail_info.dart` 不要 import `online_detail_tags.dart` 的 `fetch`；把 `flattenDetailTags`/`resolveDetailTargetId` 放同一处或抽 `online_detail_common.dart`）。实施时按最小依赖调整。

### 8.5 下载准备写缓存（核心，六源 + JS）

在 `lib/pages/online_common/batch_download_entry_resolver.dart` 每个成功拿到 detail 的分支写缓存（**同步、无 await、try/catch 吞错，绝不改变下载行为/错误路径**；放在 `checkCurrent`/`isCurrent` 之后、`_chapterPlan` 之前）：

| 分支 | 位置（拿到 detail 处） | 写入调用（示例名） |
|---|---|---|
| picacg | :90-95（`final detail = result.data;` :94 后） | `putOnlineDetailInfo(onlineDetailInfoFromPicacg(detail))` |
| jm | :106-110（:110 后） | `...FromJm(detail)` |
| komiic | :128-132（:132 后） | `...FromKomiic(detail)` |
| ehentai | :146-150（`final Gallery detail = result.data;` :150 后） | `...FromEh(detail)`（tags 用 `Gallery.tags` → flatten 裸值；**不要 `toBrief().tags`**） |
| nhentai | :159-163（:163 后） | `...FromNhentai(detail)`（全桶） |
| pixiv | :172-176（:176 后） | `...FromPixiv(detail)` |
| JS | `_prepareJsBatchDownloadPlan` :278-288（detail 非空且 id 非空后） | `putOnlineDetailInfo(onlineDetailInfoFromJs(detail, sourceKey: source.key))`（target 统一 `js:custom_js_<key>:<id>`） |
| 声明式 | :189-191 | 不写（不支持收藏到本地） |

- 写缓存**不改变现有下载行为**：detail 对象仍原样传给 `_chapterPlan`/`_singleWorkPlan`/`enqueue`；不新增网络请求；写失败只吞掉（可 `Log.warning`）。
- **不改 `BatchDownloadSession` / `BatchDownloadPlan` 公共 API**；detail 仍在闭包里供下载用。
- 同一 `select` 去重（`BatchDownloadSession.select` :169 `_items.containsKey(key)` 返回 false）→ 不会重复 prepare 同 key；并发 2（:114）时不同 key 各自写。
- 注意准备时 `comic.id` 是源原始 id（可能带 `jm` 前缀/链接），写缓存前统一 `resolveDetailTargetId`/`onlineDetailCacheTarget` 规范化。
- 潜在并发重复：用户勾选后立刻点收藏（prepare 还在飞）→ 后台补全与 prepare 各发 1 次（因为 prepare 直接调 network，不进 single-flight）。**可接受的残余窗口**；进一步优化（P1）：让 resolver 的详情获取也走 `fetchOnlineDetailInfo` 共享单飞（但要保留原始 detail 对象供 enqueue，需在 DTO 里带源对象或双返回，复杂度高，本轮不做）。

### 8.6 更新信息合并为一次详情请求（内置 2 → 1）

**现状**（`local_favorites_update.dart:158-338`）：内置分支先 `loader(comic.target)`（:256；`XxxNetwork().getComicInfo/getGalleryInfo`）取 `FavoriteInfoPatch`（name/author/coverPath + 列表 tags），再 `fetchOnlineDetailTags`（:269-273）取详情 tags → 同一接口 2 次。JS 分支 1 次 `runtime.detail`（:192-200）。

**推荐实现（保留改动最小、测试兼容）**：
1. `online_detail_info.dart` 的统一入口 `fetchOnlineDetailInfo` 按 sourceKey 分派（内置 6 源 + JS），返回 `OnlineDetailInfo`（title/author/coverPath/tags/uploader/subTitle），author/cover 口径逐源照 §5（与原 `loadComicInfo` 完全一致）。
2. 把 6 个 `built_in/*.dart` 的 `loadComicInfo` 内部从直接调用 `XxxNetwork().getComicInfo(...)` 改为 `fetchOnlineDetailInfo(sourceKey: 'xxx', target: target, ...)`，由 DTO 组 `FavoriteInfoPatch(name: info.title, author: info.author, tags: null /* 列表口径不再写回；保留旧字段可不传 */, coverPath: info.coverPath)`；`Res.error` 文案尽量沿用（缺 id/链接不可用 → 统一错误文案需对测试确认）。
   - 这样 `loadComicInfo` 先执行 → 写缓存；随后 `fetchOnlineDetailTags`（`fetchOnlineDetailInfo`）**命中同一 key 缓存 → 0 请求** → 总 1 次。
   - 保留 `loadComicInfo` 签名与 `FavoriteData` 契约；旧测试用「假 jm 源 `loadComicInfo` + `onlineDetailTagsFetcher`」仍可走（假源不经过 built_in 真实实现）→ **现有 `local_favorites_update_js_test` 16 条中内置组 5 条大概率可保留**（需逐条跑确认：`loadComicInfo` 返回的 `patch.tags` 之类断言可能因我们传 null 变化——因此建议**不改 patch.tags 的旧值**，即 `loadComicInfo` 仍可产 patch.tags=列表口径；反正更新函数不写它）。
   - JS 分支：`local_favorites_update.dart:187-247` 的 `runtime.detail` 结果 `putOnlineDetailInfo(...)` 写缓存（或者改走 `fetchOnlineDetailInfo`）；请求数仍 1。
3. 备选（若不想动 6 个 built_in）：`updateLocalFavoritesCardInfo` 内置分支改直接调 `fetchOnlineDetailInfo` 一次（name/author/cover/tags 全从 DTO），`loadComicInfo` 只用来判支持（不调用）→ 改动集中但 **19 条 `local_favorite_update_info_test` 与内置组 5 条需重写**（假源 `loadComicInfo` 注入失效）。风险更大，**不首选**。
4. **保留旧语义**：
   - `loader == null`（无 loadComicInfo）→ unsupported（`local_favorites_update.dart:249-252`）。
   - `loadComicInfo` 失败 → failed 且不取 tags（测试 :606；走缓存方案仍成立：loader 失败 → 不调 fetch）。
   - `patch.isEmpty` → unsupported 不写库（:262-264）。
   - tags 经 `sanitizeFavoriteTags`（:274-279）→ 空 → null 保留原值（:276-279）。
   - 失败隔离、串行、`onProgress`、`isCancelled`、`notifyFoldersChanged` 最后统一一次（:326-328）全部保留。
   - **author 口径一字不改**（§5）；`updateLocalFavoritesCardInfo` 其它字段/统计不变。
5. 这样「更新信息」请求数：内置 2→1、JS 1→1；且刷新缓存给后续收藏/下载复用。
6. 风险：若同一 `updateLocalFavoritesCardInfo` 批量更新多本，`loadComicInfo` 写缓存 → `fetchOnlineDetailTags` 命中（每本 1 次）——请求从 2N → N。

### 8.7 通知刷新与防闪动（批量合并 emit）

- 现状：每成功 `updateComicInfo` → `_emitAndSync`（`_publishSnapshot` + `notifyFoldersChanged` + `await synchronizeCoverOwnersNow` 全库扫描）。N 条 → N 次（§3.3）。
- **建议**：在 `LocalFavoriteGroupService` 新增批量 tags 回写 API（名字实施时定），例如：
  ```dart
  Future<int> backfillComicTags(List<({String folder, String target, int type, List<String> tags})> updates)
  ```
  一次 `_runStructural`（:2952-3001）内循环 `manager.updateComicInfoWithoutNotification(folder,target,type,tags: tags)`（只 tags）→ 统计 changed；**若 changed > 0 → 一次 `_emitAndSync(manager)`**（:3144-3148）→ 1 次 `_publishSnapshot` + 1 次 folders 流 + 1 次属主同步；`LocalFavoritesManager` 加对应公开入口（`local_favorites_comics.dart` extension）。数据层「without notification」已有（:298-358）。
  - 好处：N 次全库扫描 → 1 次；N 次 folders 流事件 → 1 次（避免 `comic_tile.dart:636`、`local_comic_detail_page.dart:925`、`download_page_logic_view.dart:110`、`main_favorites_page.dart:546-559` 的重复 rebuild）。
  - 代价：改 `LocalFavoriteGroupService` + manager extension + 新测试；是 120 既有「更新信息」也会受益的改进（可作为本主题 P0-2）。
  - **退路**（若计划不愿动 group service）：后台补全逐条 `updateComicInfo`（行为正确，通知 N 次）。当前 `_isRemoteView==true` 时 `_handleFoldersChanged` 直接 return（`main_favorites_page.dart:546-549`，即网络收藏/搜索视图下收藏页不重载），所以用户当前视图闪动风险低；但屏外监听者仍有 N 次 rebuild。至少应在计划里写明该风险。
- 另：`notifyFoldersChanged` 后 `manager.synchronizeCoverOwnersNow()` 无条件全库扫描（与 `_favoritedTargetsDirty`/`_coverOwnersDirty` 无关）——若批量 API 合并，则只扫一次。**不要**在后台补全里手动再调 `notifyFoldersChanged()`（`updateComicInfo` 已做；重复调会再 emit 一次）。
- 写库结果提示（`showLocalFolderCopyFeedback` :320-334 → `showOperationFeedback`）与后台补全互不影响：提示在前（面板关闭后同步触发），后台补全静默。

### 8.8 失败 / 超时 / 取消 / 页面销毁

- 后台补全失败（fetch null/空/异常、update 抛错）：**静默**（列表 tags 已写入库）；可 `LogManager` 计数。
- 超时：`fetchOnlineDetailTags` 15s（`online_detail_tags.dart:47`）；不加重试（避免请求放大）；下次「更新信息」可重试。
- 页面销毁：后台函数不依赖 `BuildContext`/`State`；`unawaited` 启动后继续；`LocalFavoritesManager`/`LocalFavoriteGroupService` 为全局单例（`LocalFavoritesManager.cache` :654-659），可继续写库。**调用点要在 `if (!mounted) return;` 之前启动**（`network_favorites_page.dart:730`、`online_search_result_page.dart:1406`；单条 `:1494` 前）。
- 取消：无（写库已成功，不应被页面销毁中断）；无 UI 取消。
- 重复/并发：`updateComicInfo` 串行队列保证写入有序；多次后台补全幂等。

### 8.9 旧数据 / 已存在 / 边界

- **旧数据不自动迁移**：不扫描本地库全量；只在用户这次点了「收藏到本地」的写入结果范围内（含 `alreadyPresent` 建议）补。旧条目仍可手动「更新信息」（120 口径不变）。
- 同一 target 出现在多个夹：fetch 1 次、写多夹（`relations` 多条）。
- 同一 target 不同 source（type）：items 以 `(type.key,target)` 去重（`buildOnlineFavoriteItems`）；`updateComicInfo` 按 `(target,type)` 定位（不会串源）。
- `outcome.allCompleted` 为 false（部分失败）：成功的 relations 照样补（按 relation 过滤），失败的不补。
- `alreadyPresent` 且旧 tags 为空/旧列表口径 → 详情非空即更新（推荐）；如果用户不同意，改为只补 `added`（一处过滤）。
- 标签含英文逗号：`tags.join(',')` → `split(',')` 会拆（120 已知风险，不修）。
- 空 tags / 详情失败：不写（保留已写库列表 tags）。
- 面板取消 → 无 outcome → 不补。
- 面板新建夹成功 → target 名在 results（`_ensurePendingFolders` 后 addComics）→ 正常补。
- 面板新建夹失败 → 在 `targetFailures` → 不补。
- 写入过程中用户删除条目（后台补全期间）→ `updateComicInfo` false（找不到行）→ 视为 noChange，不重加。
- 补全与「更新信息」并发：都走串行队列；后写覆盖（同 tags 时 false）。缓存保证同 key 只取一次（若先后相差 < TTL）。
- 页面关掉后 `_batchSelectedComics.clear()`（`_cancelBatchSelection` :408-412 / `_clearBatchSelection` :1088-1094）不影响：后台参数已提取独立列表。

### 8.10 本轮范围建议

- **P0（必须）**：① 三个调用点删 enrich 阻塞/进度/拦截，立即弹面板/对话框；② 写后后台补全 helper + 从 `outcome`/`addComic` 取写入关系（含 `alreadyPresent` 建议）+ 不依赖页面；③ 统一详情入口 + 内存缓存 + single-flight + 下载准备六源+JS 写缓存；④ 更新信息合并为一次请求（保留 author 口径与既有语义）；⑤ 批量 tags 回写合并通知（若范围允许；否则逐条 update 写明风险）；⑥ 测试重写/新增 + `dart analyze`。
- **P1（可后续）**：详情页写缓存（7 个详情页入口）；JM `_ensureJmEp` 走缓存；下载准备与收藏共享 in-flight；`OperationFeedbackTicket.update` 无调用方后的清理；`enrichOnlineFavoriteItemsWithDetailTags` 若确认无调用方后的去留。
- **P2**：跨重启持久缓存；`loadComicInfo` 回调清理/统一；旧数据批量迁移；面板/详情页其它信息统一；请求并发/节流策略调整。

---

## 9. 风险与未验证项

1. **缓存内存/时效**：TTL 内「更新信息」可能用旧详情（5 分钟）；测试全局缓存串扰（须 `clear`）；`OnlineDetailInfo` 含 tags 列表，容量 128 × 数十 tags 很小。
2. **`updateComicInfo` 返回 false 语义**：后台补全必须当 noChange（不是失败）；否则误报。若改为批量 API，同样只统计 changed。
3. **通知风暴**：逐条 `updateComicInfo` → N 次全库封面属主扫描（`synchronizeFavoriteCoverOwners` 逐表全行）；建议批量合并；退路逐条需计划确认接受。
4. **`alreadyPresent` 是否补**：与「旧数据不自动迁移」的边界需用户/计划拍板（建议补，写明理由）。
5. **下载准备写缓存的时机**：必须在 success detail 之后；任何异常吞掉；不改 enqueue 输入、不改错误文案；`isCurrent=false` 早退时不写（与行为一致）。写缓存不应导致 prepare 失败。
6. **JS target 规范化**：`js:custom_js_<key>:<id>` vs 裸 id 必须统一 key；`resolveDetailTargetId` 对 JS 原样 → 用 `JsComicIdentity` 统一。
7. **EH/NH/Pixiv 口径**：EH `Gallery.tags` 值裸标签（`eh_models.dart:25`；`toBrief().tags` 带 namespace，只给下载/列表）；NH 全桶（`NhentaiComic.tags` Map）；不得混用下载口径。
8. **更新信息合并**：author 口径（`resolveEhAuthorsFromFlatTags`/`resolveNhentaiAuthors`/`authors.join(', ')`/`(uploader ?? subTitle)`）与失败/unsupported/空 patch 语义必须逐条保持；`local_favorites_update_js_test` 内置组 5 条与 `local_favorite_update_info_test` 19 条要跑；`loadComicInfo` 错误文案若变化需改测试/保文案。
9. **并发窗口**：勾选（prepare 在飞）→立刻收藏：后台补全与 prepare 各取 1 次（未共享 in-flight）——残余；P1 优化。
10. **详情页不写缓存**：详情页看过再收藏仍 2 次（P1）。
11. **真实网络/限速**：各源详情接口限速（NH 匿名 20/min 等未查证）；`fetchOnlineDetailTags` 15s 超时；后台补全串行；不新增并发。
12. **Pixiv `PixivComicInfo.tags` 已翻译优先+去重**（:307-308）→ 与详情页一致（120 口径）；不影响。
13. **未验证**：`_ensureJmEp` 之外的源下载执行是否再取详情；真实 `getGalleryInfo`/`getComicInfo` 返回与限速；`updateComicInfo` 批量 API 的性能；`unawaited` 后台写库在 app 退出时被终止（未写 tags 但已写列表 tags，可接受）。
14. **`_copyToLocal` 单条**：`showDialog` 不是 sheet；`folder` 是局部变量；补全参数在 `addComic` 后立即构造（`folder!`）；`if (!parentCtx.mounted) return;`（:1494）之前启动后台；`status == failed` 不补。
15. **`onlineDetailTagsFetcher` 注入与缓存**：`fetcher != null` 时走原直通（不读/写缓存）以保持 120 测试语义；缓存/单飞用独立 `OnlineDetailInfoFetcher` 测试。

---

## 10. 测试影响面与改造清单

| 文件 | 现状 | 影响 |
|---|---|---|
| `test/online_favorite_tags_enrich_page_test.dart`（18 条；120 finalize 回写） | 全部围绕阻塞 enrich / 进度 Overlay / 两条目 0/2→1/2 / 选择变化 / 页面卸载 / 下载并发拦截（:773、:821）、弹窗遮挡重影（:1134、:1207）等 | **全部重写或删除**：改「点收藏立即弹面板（fetcher 永不完成/挂起也弹出）」；「写库后后台补全（fake 可控 Completer：先面板 → 写库 → 后台完成 → 库中 tags 变详情」；「详情失败 → 库保持列表 tags」；「取消面板 → 不写/不补」；「页面 pop 后补全仍完成」；「已存在也补」；「下载提交中不弹面板」；「下载准备写缓存 → 收藏 0 次请求」。原进度/Ticket/选择变化/拦截/重影用例删 |
| `test/online_search_local_favorite_test.dart`（10 条） | 注入 `onlineDetailTagsFetcher: (_, __) async => null` 避免真联网；断言写库（jm/JS target/type） | **保留注入**（否则后台补全真联网）→ 保持 120 已有 fake 语义（fetcher 非空走直通）；按新时序把「收藏前 enrich」断言调整（现断言 `comic.tags` 来自列表时，需 `await` 后台 / 用 fetcher 空 → 库 tags=列表 tags 不变）；`pumpAndSettle` 可能要等后台 future |
| `test/network_favorites_local_favorite_test.dart`（15 条） | 同上（`onlineDetailTagsFetcher` 注入；多夹/单条/已存在/部分失败/新建夹/底栏等） | 同上；单条 `_copyToLocal` 顺序变化（不再先 await enrich）；「单条转存 JS 再次确认报已存在」等保持；新增「单条后后台补 tags」用例 |
| `test/online_detail_tags_test.dart`（31 条） | flatten / resolve / 默认分派 / fetch / enrich | **可保持不变**（`fetcher` 注入直通；`fetchOnlineDetailTags` 委托仍同返回值；`enrich` 保留）。如把 `fetchOnlineDetailTags` 改为经缓存：在 `setUp` 清缓存 / `fetcher != null` 直通即可 |
| `test/local_favorites_update_js_test.dart`（16 条） | JS 组（:302 起）+ 内置组（:471 起，假 jm 源 `loadComicInfo` :484 + `onlineDetailTagsFetcher` :517/:555/:577/:596/:617） | 若按 §8.6 方案 A（built_in 走统一入口，测试用假源 + fetcher 仍走直通）→ **应全部保持**；若采用备选（update 直接走 DTO）→ 内置组 5 条重写。新增「更新信息 1 次请求（命中缓存 0 次）」缓存测试 |
| `test/local_favorite_update_info_test.dart`（19 条） | 更新 API（`updateComicInfo` 语义 U01-U07）、批量流程 U05/U06 | **不变**（`updateComicInfo` API 未改；批量 API 若新增，另加测试） |
| `test/local_folder_copy_sheet_test.dart`（14 条）、`test/local_folder_copy_sheet_write_test.dart` | 面板本身 | **不改**（面板零行为变化；若新增 outcome→targets 提取 helper 可加纯函数测试） |
| `test/operation_feedback_test.dart`（26 条） | 含 `OperationFeedbackTicket.update` 用例 | 若保留 update API → **不改**；若计划要清理 → 删对应用例 |
| `test/batch_download_action_bar_local_favorite_test.dart`、`test/online_search_batch_queue_test.dart`、`test/network_favorites_batch_queue_test.dart` 等 116/118 回归 | 多选/下载/队列 | 预期不回归；需跑 |
| 新增 `test/online_detail_info_test.dart`（建议） | — | 缓存 key 规范化（jm123/123、pixiv 链接、JS 包装/裸 id）、TTL 过期、容量上限、失败/空不缓存、single-flight（并发同 key 1 次）、“fetcher 直通不走缓存”、`put` 覆盖、`clear` |
| 新增后台补全测试（可并入 `online_favorite_tags_backfill_test.dart` 或 `online_detail_tags_test.dart`） | — | 从 outcome/relations 提取 added+alreadyPresent；failed/targetFailures 不补；同 target 多夹只 fetch 一次；详情失败不写；update false=noChange；抛错不中断；不依赖 context（无 widget）；`unawaited` 后库可读 |
| 新增下载准备写缓存测试（可并入 `batch_download_entry_resolver` 现有测试/新文件） | — | 六源 + JS 准备成功后缓存里出现该 key 的全信息（不改变 enqueue/detail 行为）；失败不写；`isCurrent=false` 不写；不改现有下载测试断言 |
| 新增更新信息合并测试（缓存命中） | — | 先 `put`/先 `loadComicInfo` 写缓存 → 随后 `fetchOnlineDetailTags` 0 网络（计数 fake）；总 1 次请求；author 与旧口径相同 |

**跑法**：`flutter test --no-pub --concurrency=1 <files>`（不联网；`dart analyze lib` 0）。改后先跑 `online_detail_tags_test` 31、`local_favorites_update_js_test` 16、`local_favorite_update_info_test` 19、`online_favorite_item_builder_test` 24、`operation_feedback_test` 26、`local_folder_copy_sheet_test` 14、`local_folder_copy_sheet_write_test`、`online_search_local_favorite_test` 10、`network_favorites_local_favorite_test` 15、新测试；再跑 116/118 回归（`batch_download_action_bar_local_favorite_test`、`online_search_batch_queue_test`、`network_favorites_batch_queue_test`、`batch_download_*` 等）。
**已知环境失败**：`network_favorites_batch_download_test.dart` tearDownAll `sqlite3.dll`（120 既有，不属本轮）。

**测试注意**：
- 页面级「立即弹面板」用例用 `Completer` fake fetcher 控制（未完成时面板必须已出现）；不要在 `pump` 前 `await` fetcher。
- 后台补全需 `await tester.pump()` 多轮或 `tester.runAsync` 让 `unawaited` future 落盘；断言库 tags 用 `LocalFavoritesManager().getAllComics(folder)`（同步读）。
- 不真联网：页面/更新测试必须有 `onlineDetailTagsFetcher` fake（120 既有教训：否则初始化 JmNetwork 持有 sqlite 导致 tearDownAll 删除失败）。
- 全局缓存要 `setUp(clearOnlineDetailInfoCache)`；`fetcher != null` 直通避免污染。

---

## 11. 需要改 / 新增的文件清单

| 文件 | 改动 | 类型 |
|---|---|---|
| `lib/foundation/online_detail_info.dart`（新，建议） | `OnlineDetailInfo`、`OnlineDetailInfoFetcher`、缓存（TTL/容量）、single-flight、`fetchOnlineDetailInfo`/`putOnlineDetailInfo`/`onlineDetailCacheTarget`/`clear…`；逐源 DTO 映射（author/cover/tags 口径） | 新增 |
| `lib/foundation/online_detail_tags.dart` | `fetchOnlineDetailTags` 委托统一入口（`fetcher != null` 直通）；保留 `flattenDetailTags`/`resolveDetailTargetId`/`enrich`；新增 `backfillLocalFavoriteDetailTags`（+ `LocalFavoriteTagBackfillTarget`/report）；可选：`OnlineDetailInfo` 迁入/转发 | 改 |
| `lib/pages/favorites/network_favorites_page.dart` | `_collectSelectedToLocalFavorites` 删 enrich/await 守卫/进度；立即弹面板；面板后启动后台补全（`mounted` 判断前）；单条 `_copyToLocal` 同；删 `_enrichLocalFavoriteTags`/`_show…`/`_hide…`/字段/`_enriching` 及 4 处拦截/`dispose` 调用；保留 `isSubmitting` 入口检查、`_isSameBatchSelection` 退出、skipped 提示 | 改 |
| `lib/pages/online_search/online_search_result_page.dart` | 同上（无 `_copyToLocal`）；保留 `_enqueueBatchSelection` 的 118 逻辑（仅删 `_enriching` 拦截） | 改 |
| `lib/pages/online_common/batch_download_entry_resolver.dart` | 六源 + JS 成功拿 detail 后写缓存（try/catch，不改行为）；不改 `_chapterPlan`/`_singleWorkPlan` 逻辑 | 改 |
| `lib/comic_source/built_in/{picacg,jm,ehentai,nhentai,komiic,pixiv}.dart` | `loadComicInfo` 内部改走统一详情入口（同 sourceKey；author/cover 口径原样）；保留签名/`Res` 语义与 `FavoriteInfoPatch`（`tags` 可继续列表口径） | 改（若采用 §8.6 方案） |
| `lib/foundation/local_favorites_update.dart` | 内置分支保持 `loader` + `fetchOnlineDetailTags`（第二次命中缓存 → 1 次总请求）；JS 分支失败/成功写缓存（`put`）；不改变字段/统计/取消语义；可加注释说明 1 次请求 | 改（小） |
| `lib/foundation/local_favorite_group_service.dart` + `lib/foundation/local_favorites_comics.dart` | （建议）新增批量 tags 回写 API（一次 `_runStructural` 内 `updateComicInfoWithoutNotification` × N + 一次 `_emitAndSync`）与 manager 入口；或复用逐条 `updateComicInfo`（退路） | 改（可选，视 P0 范围） |
| `lib/foundation/batch_download_session.dart` | **不改**（缓存走 resolver，不靠 session 公共出口） | 不改 |
| `lib/pages/favorites/local_folder_copy_sheet.dart` | **不改**（面板/outcome 已足够） | 不改 |
| `lib/components/operation_feedback.dart` | 可不动（`update` 保留）；若计划清理再议 | 不改/可选 |
| `lib/pages/online_comic/*`（7 个详情页）、`online_download_manager.dart`（`_ensureJmEp`） | **P1**：详情页 `loadData` 成功写缓存；`_ensureJmEp` 走统一入口 | 后续 |
| `test/online_favorite_tags_enrich_page_test.dart` | 重写/删除 18 条 → 新时序测试 | 改 |
| `test/online_search_local_favorite_test.dart`、`test/network_favorites_local_favorite_test.dart` | 保持 fetcher 注入；时序断言调整 + 新补全用例 | 改 |
| `test/online_detail_tags_test.dart` | `fetcher` 直通下保持 31 条；如需缓存 setUp 清 | 小改/不改 |
| `test/local_favorites_update_js_test.dart` | 方案 A 下应保持；补「缓存命中 0 次」用例 | 小改 |
| `test/online_detail_info_test.dart`（新）、后台补全/下载准备写缓存测试（新） | 缓存/单飞/写后补全/下载准备写缓存 | 新增 |
| `docs/计划/round-01/120-计划-收藏到本地详情全量标签.md` | 末尾追加 `## 13. …（2026-12-20）`（按「同主题追加章节、不改旧章节」），记录本反馈、决策、文件、实测 | 追加 |
| `docs/架构/00-总览.md`、`docs/架构/favorites.md` | 同步「不再前置 enrich；写后补全；统一详情缓存/单飞；更新信息 1 次」当前状态（实施后） | 改 |
| `交接待办.md` | 执行后新增/更新待办（真机验收、未做项）；120 的 148/149 对应更新（不标闭环除非真验） | 改（实施后） |

**不改**：`lib/foundation/online_detail_tags.dart` 的 `flattenDetailTags`/`resolveDetailTargetId`/`enrich` 公共签名与语义（保留）；`buildOnlineFavoriteItem(s)` 同步纯构造契约；`showLocalFolderCopySheet` 签名/默认值；`LocalFavoritesManager.updateComicInfo` 签名与实现语义；`BatchDownloadSession`；`OnlineDownloadManager.tasks`；`FavoriteData.loadComicInfo` 签名（保留）。当前阶段（本次调研）**只写本文件**，以上清单待计划确认。

---

## 12. 文档回写建议

- 本次是 120 主题的**后续反馈**（不是新主题），按项目规则在 **120 文档末尾追加章节**（`## 13. 收藏到本地免等待 + 后台补全 + 一次详情全信息缓存（2026-12-20）`），顶部 `状态:` 维持/更新，不修改旧章节；实施完成后在 120 末尾按「执行者 + 时间」追加事实层/经验层（含测试数字、改的文件、残余风险）。
- 本 121 是**调研**文档（事实与本方案快照）；120 追加时引用本文件、不要复制全文。
- 实施后同步 `docs/架构/00-总览.md` / `docs/架构/favorites.md` 中 120 段（「先 enrich 再弹面板」「进度 Overlay」「下载准备不写缓存」等描述将失效）。
- `交接待办.md`：真机验收项（收藏立即弹面板无等待、后台补全后本地 tags 为详情全量、下载准备后收藏 0 额外请求、更新信息 1 次请求）与未做项（P1/P2）按格式更新；120 的 148/149 不随意标完成。
- 编号：121 未被占用；若写入时被并行占用按任务书顺延并在头部编号说明里记录（本次为 121）。

---

## 13. 用户原话回应（「下载等待不就顺带取详情了吗」「一次获取全信息」）

1. **「下载的等待确实在顺带取详情」——对**：批量下载准备（勾选即开始）对六源 + JS 每本都调详情接口（`batch_download_entry_resolver.dart:90/106/128/146/159/172/278`），拿到的对象就是详情（`Gallery`/`NhentaiComic`/`JmComicInfo`/`PicacgComicItem`/`KomiicComicInfo`/`PixivComicInfo`/`JsComicDetail`）。
2. **但收藏到本地现在并不读这份详情**：它只被 `_chapterPlan`/`_singleWorkPlan` 的 `enqueue` 闭包捕获并交给下载任务（`batch_download_entry_resolver.dart:124-125/155-156/299-300`）；`BatchDownloadSession.selections` 只暴露 `key/title/state/error`（`batch_download_session.dart:138-146`），没有 detail/tags 出口。所以「下载过」与「收藏到本地」目前是两次独立请求。
3. **不能直接拿「下载结果/已下载记录的 tags」当本地收藏 tags**：EH 下载口径 `toBrief().tags` 带 `namespace:`，而详情口径 `Gallery.tags.values` 是裸标签；NH 下载只取 `Tags` 桶，而详情是全桶（120 §3.2；`eh_models.dart:63-70`、`nhentai_network/models.dart:77`）。**但下载准备阶段的原始 detail 对象本身就是详情全量口径**，可以直接 `flattenDetailTags` → 所以我们要做的是「把准备阶段已取到的详情写进统一缓存」，而不是假设「下载记录里就有」。
4. **结论**：不是「下载时已经有所以收藏不用取」，而是：
   - **下载准备 → 写统一详情缓存**（六源 + JS，零额外请求）→ 之后收藏到本地（后台补全）命中缓存 **0 次请求**、更新信息 **0 次**（若缓存未过期）；
   - 未命中 → 收藏到本地后台补全 **1 次**（与现状同，不阻塞）、更新信息合并为 **1 次**（现状 2 次）；
   - 请求总数只降不升；同时「更新信息」也从「loadComicInfo + fetchOnlineDetailTags」两次合为一次。这就是「一次获取能全信息，而不是后面又有多的请求」的落点。

---

## 14. 待确认 / 拍板项（给 lead / 计划）

1. `alreadyPresent`（已存在）是否补 tags → 建议**补**（用户主动这次收藏动作 + 最终全量）；备选只补 `added`。
2. 是否新增「批量 tags 回写」合并通知 API（改动 group service）→ 建议 P0；退路逐条 `updateComicInfo`（N 次全库扫描/通知，需接受）。
3. 「更新信息」是否默认命中 TTL 缓存（可能 5 分钟内旧详情）→ 建议是（用户要省请求）；可加 `useCache:false` 强制刷新。
4. 缓存 TTL/容量 → 建议 5 分钟 / 128。
5. `OperationFeedbackTicket.update` 是否顺手清理（无业务调用后）→ 建议保留（公共 API；不在本主题强求）。
6. P1 是否本轮做：详情页写缓存、JM `_ensureJmEp` 走缓存、prepare 与收藏共享 in-flight。
7. 更新信息合并采用「built_in `loadComicInfo` 内部走统一入口（保测试，推荐）」还是「update 函数直接走 DTO（改动集中但重写测试）」。
8. 测试数字与真机验收：实施后需重跑并回写（本调研未跑测试、未改代码、未联网）。
