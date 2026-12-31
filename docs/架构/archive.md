# 压缩包（zip / cbz）章节识别与密码操作

> 核实日期：2026-12-05（按 `docs/计划/round-01/61-计划-压缩包根组封面成章与章节键错位修复.md` 执行后）。范围：`buildArchiveEpisodes` 的目录分组、封面排除与章节键，以及读取 / 导出 / 服务端消费契约。
> [#6](https://github.com/cliallo-shiki/PicaKeep/pull/6) 记录了压缩包手动测试。各类样包与 Android 交互的逐项验证范围见 61 号计划 §11。
> 2026-12-28 补充「忘记密码」入口的显示条件、确认流程与界面测试。

## 1. 入口与职责

| 符号 | 位置 | 职责 |
|---|---|---|
| `buildArchiveEpisodes` | `lib/foundation/archive/archive_episode_builder.dart:36` | 用 `ArchiveIndex.imageEntries` 分组，产出 `episodeFiles`（`Map<int, List<String>>`，值为 `archive://` URI）+ `realNames` |
| `archiveReadingPageUris` | 同文件 `:30` | 页列表层剔封面；**全剔光回退原列表** |
| `pickArchiveCoverEntry` | 同文件 `:101` | 选封面：先按 `_kArchiveCoverNames` 顺序命中文件名，否则取 `buildArchiveEpisodes` 排序后首个非空章的第一页 |
| `_kArchiveCoverNames` / `_isArchiveCoverEntry` | 同文件 `:15` / `:22` | 封面名单与判定的**唯一来源**，选封面 / 列页 / 分组三处共用 |
| `LocalLibraryComicItem.canForgetArchivePassword` | `lib/foundation/local_library.dart` | 详情页按钮、更多菜单和下载信息面板共用。仅本地加密压缩包在当前路径有会话密码时显示「忘记密码」。 |
| `confirmForgetArchivePassword` | `lib/components/archive_password_dialog.dart` | 提醒压缩包会重新锁定，下次打开需要输入密码。仅点「确认忘记」才返回真，取消、返回或点弹窗外部均保留密码。 |

扫描时，未加密的压缩包也会被标为 `archivePasswordMatched`。该标记不能单独用来判断是否有可忘记的密码。
用户确认后，页面会再次检查当前条目和会话密码。若页面已关闭、条目已切换或密码已清除，则不再执行操作。

## 2. 分组规则

- 输入是 `ArchiveIndex.imageEntries`（`archive_models.dart:78-79`：非目录且扩展名 ∈ jpg/jpeg/png/webp）。**`imageEntries` 不排封面**，这是有意的：封面选取链依赖它能看到 `cover.*`。
- `buildArchiveEpisodes` 先按文件名剔封面，再分组（见 §3）。
- 公共前缀 = 所有（过滤后）图片路径的最长公共目录前缀；去前缀后第一段目录名为组键，无 `/` 者归根组 `''`。
- **单组**：`episodeFiles = {0: uris}`、`realNames = [组名]`（平铺包、仅封面包、单章节目录包）。
- **多组**：根组（若存在）排第一，子目录按 `_naturalCompare` 自然序；根组与子目录一起编号为连续的 **`1..N`**，`realNames` 与键顺序一一对应（根组真实名为 `''`）。

## 3. 封面排除与「剔光回退」

- 两层排除：分组前（`buildArchiveEpisodes`）与页列表（`archiveReadingPageUris`）；两层都调 `_isArchiveCoverEntry`，名单只有 `cover.jpg/jpeg/png/webp`（小写比较）。
- 分组前过滤后若为空，**必须回退原列表**：否则仅含封面的包会从 1 章变 0 章，且 `pickArchiveCoverEntry` 的回退分支连带失效。回退后仅封面包仍是单组 `key 0`，页列表剔光回退 1 页封面（既有约定）。
- 已知边界（非 bug，勿当回归）：① 子目录内只有封面时，该组被整体过滤掉，章数 −1；② 正文页若真名恰为 `cover.*` 会被剔除，与既有阅读列页行为一致。

## 4. 章节键与读取 1-based 契约

- 读取侧现状：详情页第 i 块 `readEp = comic.eps.length > 1 ? i + 1 : 0`（`lib/pages/local_comic_detail_page.dart:3696`、`:3701`）；取章 `episodes[ep]`（`lib/foundation/local_library_static.dart:376`）。
- **契约（谁必须遵守：`buildArchiveEpisodes` 输出方）**：单组恒 `key 0`（`hasEp=false`，读取走 `ep=0`）；多组恒 `1..N`（根组占 `1`），块下标 `i` ↔ 键 `i + 1` 一一对齐。**多组分支禁止再写 `key 0`**——否则块 0 会跳过根组、末块越界为空。
- 显示名：`archiveDisplayChapterNames` → `buildArchiveChapterDisplayName`（`local_library.dart:1810-1844`）；真实名为空时回退 `eps[index]`（单章「全部」，多章「第 N 章」）。
- 多章判据 `hasMultipleEpisodes`（`local_library.dart:388-392`：`length > 1 || (!containsKey(0) && containsKey(1)) || eps.length > 1 || downloadedEps.length > 1`）在新键下语义不变。
- 键在 `local_library_scan.dart:1142-1218` 扫描入库时重建；**修复生效需重启或重扫一次 catalog**。

## 5. 消费点清单（`buildArchiveEpisodes` 的全部直接调用点）

| 消费点 | 用法 | 键统一后是否需改 |
|---|---|---|
| `lib/foundation/local_library_scan.dart:1163` | 原样入库 `episodeFiles` / `downloadedEps`（键派生）/ `eps` / `realNames` | 否 |
| `lib/foundation/local_library_static.dart:355-393` | `episodes[ep]` 按 1-based 键精确取章，再页级剔封面；单组与 `ep 0/1` 回退 | 否 |
| `lib/server/local_resource_scanner_custom.dart:344-384` | `keys.toList()..sort()` 后按位置 `i` 生成 `index: i + 1`、标题 `realNames[i]`、页取 `sortedEpisodeIndexes[i]` | 否（位置式，非键式） |
| `download_export_core.dart:139-175`（目录源 `_listIndexedFiles`） | 章名按**枚举位置** `episodeNames[i]` 取 | 已同步 |
| `download_export_core.dart:288-312` + `:333-341`（归档源） | `chapterIndex` 存**枚举位置** `i`，章名 `episodeNames[i]` | 已同步 |
| `pickArchiveCoverEntry` 回退（`:101` 内） | 取 `buildArchiveEpisodes` 排序后首个非空章 | 否 |
| `LocalLibraryComicItem.createLocalReadingData` → `eps_view.dart` 的「已下载」角标 | 多章压缩包在进入阅读器时把从 1 开始的章键换算为从 0 开始的位置。单组、已含 0 的旧键和非压缩包原样传递 | 仅换算阅读器副本。建章、取页和导出仍使用原键 |

## 6. 测试

- `test/archive_password_action_test.dart`：模拟压缩包扫描状态，检查详情页和下载信息面板的按钮，覆盖未加密、解锁后、同路径替换文件及确认、取消、返回、点弹窗外部的情况。
- `test/archive_episode_builder_test.dart`：零 IO 直接构造 `ArchiveIndex`，覆盖 8 条分组/键契约（用户案例、无顶层同型、平铺、根封面+双子目录、仅封面回退、自然序、根散图+子目录、纯多子目录防回归）。
- 回归面：`test/download_directory_visibility_test.dart`（平铺 store zip 页数）、`test/image_favorite_open_target_test.dart`（纯多子目录 `{1,2}` 与 `loadEp(1/2)`）、`test/illust_archive_page_count_test.dart`（独立页数口径）、`test/download_export_core_test.dart`、`test/local_search_cover_recovery_test.dart`（封面物化走名字命中链）。

## 7. 未验证 / 不要过度承诺

- 手测记录没有逐项列出样包、平台和操作。仍需按 61 号计划 §7.5 复核重扫后的单章与双章包、平铺页数、导出再导入的一致性。
- `test/image_favorite_open_target_test.dart` 覆盖了首末章下载状态及原键取页。真机仍需核对正序、倒序与点击跳转。根封面加两个各有正文页的子目录应显示两章。
- [#8](https://github.com/cliallo-shiki/PicaKeep/pull/8) 已检查浅色与深色弹窗。Android 上仍需分别从详情页、更多菜单和下载信息面板检查入口、取消与重新锁定，见交接待办第 95 项。
