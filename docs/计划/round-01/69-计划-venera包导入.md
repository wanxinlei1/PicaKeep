状态: 持续中（§0–§14 已完成；§15「nhentai 导入封面 URL 归一（双后缀 + 协议相对）」2026-12-15 已实现并测试，同日下午真机验证通过：nhentai 封面正常显示，见 §15.5）
类型: 计划
涵盖: 设置 → 导入导出新增 `.venera` 包导入通道：收藏夹与作品收藏、阅读历史、图片收藏行展开、Cookie、账号的转换与写入；含 UI 扩展名分派与测试；含导入封面地址的 nhentai 域归一（§15）。不含已下载目录扫描、在线反搜匹配、设置导入、桌面端直读。
创建时间: 2026-12-05 15:15
最后修改时间: 2026-12-15 19:50
来源/作者: 主代理兜底（子代理 `plan-venera-package` 连续三次未落盘，按《多代理统筹规范》§13.4 由主代理接手；经三轮独立审查：第一轮 5 条 must-fix、第二轮 3 条新问题、第三轮通过）
关联计划: `docs/计划/round-01/60-调研-venera导入功能重合对照.md`（事实基线，必读）
编号说明: 同轮 `round-01` 内已占用 00~68，本计划取 69；不复用断号

# 69 · 计划 · venera 数据包（.venera）导入

## 0. 结论摘要

1. **做什么**：在「设置 → 导入导出」新增「导入 venera 数据包（.venera）」，把 venera 的导出包转换为本仓数据，覆盖 **收藏夹 + 作品收藏、阅读历史、图片收藏（行展开）、Cookie、账号** 五个生态。
2. **不做什么**：不做已下载目录扫描、不做在线反搜匹配、不导入设置、不做桌面端直读 venera 数据目录（均见 §5）。
3. **依赖**：无前置计划；但「图片收藏 `cover` 的真实路径回填」依赖后续「已下载导入」计划，本计划只做空串占位。
4. **核心风险**：venera 与 PicaKeep 的三张表（收藏夹、history、image_favorites）列名/主键/基准全不同，**绝不能用通用 `mergeSqliteDatabases` 合并**，必须专用转换器；收藏**绝不可直写**，必须走 `LocalFavoriteGroupService`。
5. **验收口径**：新增 `test/user_data_transfer_venera_test.dart` 全绿 ＋ 现有 `test/user_data_transfer_test.dart`、`test/user_data_export_modes_ui_test.dart`、`test/settings_layout_import_test.dart` 不回归 ＋ `dart analyze` 在触碰文件上 0 新增告警。
6. **用户最新决策**：非本仓内置的源统一标「自定-源名」（`custom_<key>`），不占用既有枚举 3/4/7/8/9（§6.2 步骤 4 有完整算法）。

---

## 1. 任务目标

在 PicaKeep 现有用户数据导入导出框架上，**并列新增一条 `.venera` 包导入通道**，使得从 venera（`venera-app/venera`，v1.6.3）导出的 `.venera` zip 能被直接转换并合并进本仓，且：

- 转换后数据能被本仓既有的收藏页、历史页、图片收藏页、已下载页正常读取与展示；
- 重复导入幂等（不产生重复收藏/历史/图片收藏）；
- 任一生态失败不拖垮其它生态，并在导入结果里逐生态给出可读的成败摘要；
- 不破坏现有 `.picadata` 导入的既有行为与测试。

---

## 2. 当前理解的用户意图

用户原话要点（经提炼，非逐字）：

- 「直接在导入导出功能那里，增加对 venera 的导入，导入的时候直接把对方的数据库转为我们项目的数据库的数据。」
  → 不是「原样拷贝对方数据库」，而是**语义转换后写入本仓自己的数据层**。
- 「先出包导入的计划吧。」
  → 本轮只规划**包内数据**，不含已下载目录扫描与在线反搜。
- 「除了已有的源其他的直接标自定-源的名字，就不占用现有的了吧，或是即使占有也直接往后面排一点吧。」
  → 非本仓内置源一律 `custom_<key>` + 显示「自定-源名」，不占用 3/4/7/8/9 枚举；collision 时用后缀避让。
- 「设置不用没必要。」
  → 设置不导入。
- 已确认的其它决策：已下载走目录扫描（另立计划）、图片收藏 `cover` 靠扫描生成（本计划先占位）、不做桌面端直读。

**产品语义**：这是一条「把外部应用的用户资产搬进来」的迁移通道，首要是**不丢、不错、可重复**，其次才是覆盖率；识别不了的内容要如实告知用户，不能静默丢弃或伪装成已支持。

---

## 3. 事实基线

> 所有行号均为本计划写作时实际读取所得（审查时复核：题目指定的 8 处关键行号全部一致；2 处轻微偏差：`history_open_mode.dart` 的 `page` 在 `:82` 非 `:83`、`app_settings.dart` 副标题只有 `:4167` 提 `.picadata`）。
> **工作区基线（执行时必须重新确认）**：写作时 HEAD 为 `ee799cd`、54 项未提交改动；**审查时已变为 HEAD `846c634`（WIP：压缩包章节识别、在线源报错中文提示与径向动作菜单）、8 项未提交改动（4 个 lib 源码：`online_source_error.dart`、`explore_common.dart`、`explore_page.dart`、`explore_result_page.dart`）**。执行前必须重新跑 `git status` 并以实际状态为准，禁止 checkout/stash/reset/clean。

### 3.1 现有导入框架

| # | 位置 | 当前行为 |
|---|---|---|
| 1 | `lib/foundation/user_data_transfer.dart:565-567` | `import(path)` = `runWithOwnedSqliteInputLock(() => _importLocked(path))`，是整个导入窗口的进程级单锁 |
| 2 | `user_data_transfer.dart:569-759` | `_importLocked` 顺序：文件检查 → `_decodeArchive` → 预检 recovery → 分组预校验 → durable prepare → `_importSettings` → `_importOriginalProjectCollections` → `query_collections.json` → `_importCookies` → `_importComicSources` → `_importDatabase('history.db')` → 收藏（有分组走 `_commitGroups`，无分组走 `_importDatabase`） |
| 3 | `user_data_transfer.dart:192-219` | `UserDataTransferResult{ ok, message, details, warnings }` —— **已含 `warnings`**，无需扩展结构 |
| 4 | `user_data_transfer.dart:920-1094` | `_importSettings`：`entries['appdata'] ?? entries['settings']`；`decoded is! List` → 走 `:948-952` 分支，`details` 加「跳过 设置（原项目设置与本项目槽位不完全对应，不导入…）」后 `return`，**不写、不告警** |
| 5 | `user_data_transfer.dart:1452-1475` | `_importCookies`：只认 `entries['cookies.db']`；字节分发到 4 个目标（`eh_cookies.db`、`jm_cookies.db`、`komiic/cookies.db`、`cookies.db`） |
| 6 | `user_data_transfer.dart:1478-1520` | `_importComicSources`：只处理 `comic_source/` 前缀 + `.data` 后缀；改名 `Komiic.data → komiic.data`；调用 `_adaptSourceData` |
| 7 | `user_data_transfer.dart:1526-1553` | `_adaptSourceData`：`jm` 补 `uid`（来自 `id`）+ `token='logged_in'`；`nhentai` 补 `token='logged_in'`、name 缺省 `'Nhentai'`；其余原样 |
| 8 | `user_data_transfer.dart:1567-1619` | `_importDatabase`：目标库为空 → `writeVerifiedSqliteDatabase`；否则 `mergeSqliteDatabase`/`mergeSqliteDatabases` |
| 9 | `user_data_transfer.dart:1636-1647` | `_decodeArchive`：`Isolate.run` + `ZipDecoder`；**保留大小写、不剥目录前缀、不处理 `./`**、同名覆盖；目录项丢弃 |
| 10 | `lib/foundation/user_data_transfer_sqlite.dart:180-181` | `runWithOwnedSqliteInputLock`：固定槽锁（`<目标库>.__picakeep_import__`、`<目标库>.staging`），可重入 |
| 11 | `user_data_transfer_sqlite.dart:1267-1397` | `mergeSqliteDatabase`：ATTACH + **只搬列名交集** + `INSERT OR REPLACE` + 单事务 |

### 3.2 UI 入口

| # | 位置 | 当前行为 |
|---|---|---|
| 12 | `lib/pages/settings/app_settings.dart:4028` | Android 文件选择标题：`'选择要导入的 .picadata'` |
| 13 | `app_settings.dart:4030` | Android 扩展名过滤：`const <String>['picadata']` |
| 14 | `app_settings.dart:4041-4050` | 桌面分支 `FilePicker.platform.pickFiles()`，**无扩展名过滤**；`:4048` 取路径后调 `_runImport` |
| 15 | `app_settings.dart:4053-4080` | `_runImport` 直接调 `UserDataTransfer.import(path)` |
| 16 | `app_settings.dart:4161-4174` | 导入项副标题写死 `.picadata` |

### 3.3 目标数据层写入契约

| # | 位置 | 约束 |
|---|---|---|
| 17 | `lib/foundation/local_favorite_group_service.dart:1087` | `createFolder(name, {target, groupId, opId})` —— 收藏夹**唯一合法创建入口**，带 durable journal |
| 18 | `local_favorite_group_service.dart:1730` | `addComicsToFoldersAsync(folders, comics, {createdFolders, folderCreationFailures, onProgress})` |
| 19 | `lib/foundation/local_favorites_comics.dart:140-187` | ⚠️ 上述 API 内部是**笛卡尔积** `for folder { for item }`：N 个夹 × M 条 = N×M 次插入。**必须每个夹单独调一次** |
| 20 | `local_favorite_group_service.dart:1713` | `updateOrder(folders)` 写入 `folder_order` |
| 21 | `lib/foundation/local_favorites.dart:119-136` | `_favoriteSourceDisplayName` 只认 7/8/9 与 `copy_manga`/`Komiic`/`ikmmh`/`baozi`，**不认 `custom_` 前缀** |
| 22 | `lib/foundation/history.dart:550-575` | `addHistory`：行已存在时**只更新 `time`**，不覆盖 `ep/page/readEpisode` |
| 23 | `history.dart:634-654` | `saveReadHistory`：纯 UPDATE，行不存在时**静默无效** |
| 24 | `history.dart:447-464` | `_upsertHistoryInDb`：`INSERT OR REPLACE`，`readEpisode` 以 `,` 连接 |
| 25 | `lib/foundation/image_favorites.dart:51-67` | `add()` 是裸 `insert`，主键冲突**抛 `SqliteException`**；无批量接口 |
| 26 | `history.dart:400-410` | `image_favorites(id, title TEXT NOT NULL, cover TEXT NOT NULL, ep INT NOT NULL, page INT NOT NULL, other TEXT NOT NULL, PK(id,ep,page))` |

### 3.4 venera 包结构

| # | 位置 | 事实 |
|---|---|---|
| 27 | `venera/lib/utils/data.dart:26-43` | `.venera` zip **平铺**：`history.db`、`local_favorite.db`、`appdata.json`（`sync=true` 时 `syncdata.json`）、`cookie.db`、`comic_source/<文件名>`（**含 `.js`**） |
| 28 | `venera/lib/utils/data.dart:164-172` / `:191-199` | 两张旧值映射 switch：收藏 `0/1/2/3/4/6 → picacg/ehentai/jm/hitomi/wnacg/nhentai`；历史 `0/1/2/3/4/5 → picacg/ehentai/jm/hitomi/wnacg/nhentai` |
| 29 | `venera/lib/foundation/favorites.dart:523-536` | 收藏夹表：`id, name, author, type, tags, cover_path, time TEXT 'YYYY-MM-DD HH:MM:SS', display_order, translated_tags` PK `(id,type)` |
| 30 | `venera/lib/foundation/history.dart:207-221` | `history(id PK, title, subtitle, cover, time, type, ep, page, readEpisode, max_page, chapter_group)`；`:55-59` 注释 ep/page **1-based** |
| 31 | `venera/lib/foundation/image_favorites.dart:228-241` | `image_favorites(id, title NOT NULL, sub_title, author, tags, translated_tags, time, max_page, source_key NOT NULL, image_favorites_ep NOT NULL, other NOT NULL)` PK `(id,source_key)` |
| 32 | `venera/lib/foundation/appdata.dart:75-77` | `{settings: {键:值对象}, searchHistory: [...]}`，**对象格式** |
| 33 | `venera/lib/foundation/image_favorites.dart:179-212` | `image_favorites_ep` 为 JSON 数组：`[{eid, ep, maxPage, epName, imageFavorites:[{page, imageKey, isAutoFavorite?}]}]` |
| 34 | `venera/lib/foundation/comic_type.dart:30-38` | `local = ComicType(0)`；`fromKey(key) => key.hashCode` —— **type 0 同时是 local 与旧 picacg，存在歧义** |

### 3.5 `ep`/`page` 基准（**已纠正，必须照此执行**）

| 事实 | 证据 |
|---|---|
| 本仓 history `ep/page` 是 **1-based**，`0` 只是「从头/未读」哨兵 | `lib/pages/reader/reading_logic.dart:572-573` 注释「当前的章节位置, 从1开始」；`lib/pages/reader/comic_reading_page.dart:295-311` 首页写 `ep=0/page=0`、否则 `h.ep=logic.order; h.page=logic.index` |
| `0` 会被收敛为 `1` 再使用 | `lib/foundation/history_open_mode.dart:83-88`：`item.page > 0 ? item.page : 1`、`item.ep > 0 ? item.ep : 1` |
| venera 也是 1-based | `venera/lib/foundation/history.dart:55-59`；`venera/lib/utils/data.dart:225-226` 的 `comic["ep"] == 0 ? 1 : comic["ep"]` |
| **结论** | **同值直接搬，不做 ±1**；`0` 原样保留 |

> ⚠️ 注意区分：venera **页图文件名**是 0-based（`venera/lib/network/download.dart:580` 的 `$index`，`index` 从 `_index=0` 起），但那是**文件名**，与 `page` 字段无关。只有在「按页定位图片文件」时才用 `文件名 = page - 1`。

### 3.6 测试布局

| # | 文件 | 说明 |
|---|---|---|
| 35 | `test/user_data_transfer_test.dart`（3355 行） | 真实 sqlite + 真实文件 + 真实 import；`_Paths` 在 **`:61`**；`buildPackage:81`、`buildDb:137`、`folderTableSql:155`、`zipNames:329`、`closeAllDataPathHandles:217`；用例组「导入 cookie」`:3130`、「导入数据库」`:3152` |
| 36 | `test/user_data_export_modes_ui_test.dart:176-177` | 断言 `fileExtensions == ['picadata']`、标题含 `.picadata` —— **必改** |
| 37 | `test/settings_layout_import_test.dart` | 设置布局兼容，本计划不应影响它（设置走跳过分支） |
| 38 | `test/user_data_transfer_platform_test.dart` | 纯函数分派测试 |

---

## 4. 执行范围

### P0（必须完成，否则功能不可用）

- **P0-1** 新增 `lib/foundation/user_data_transfer_venera.dart`：纯解析/转换层（zip 解码 → **源 key 目录构建** → 中间模型 → 目标形状行数据），不直接写本仓业务库。
  - **源 key 目录构建是本 P0 的一部分，不是 P1**：venera 的 `type` 就是 `key.hashCode`，没有源 key 目录就无法反查内置源、无法生成 `custom_<key>`，type 映射整条链走不通（见 §6.2）。
- **P0-2** 在 `lib/foundation/user_data_transfer.dart` 新增 `importVenera(String path)` 与 `_importVeneraLocked`，复用 `runWithOwnedSqliteInputLock` 与 `recoverOwnedSqliteTempInputs`。
- **P0-3** 收藏：逐收藏夹建夹（走 `LocalFavoriteGroupService.createFolder`）→ 逐夹 `addComicsToFoldersAsync([folder], items)` → 仅对**新建**夹 `updateOrder`。
- **P0-4** 历史：**条件写**（先读本机行，仅本机无行或包内 `time` 不早于本机时写；`max_page` 空时保留本机值），`ep/page` 同值搬，`readEpisode` 并集。**禁止整行 `INSERT OR REPLACE`**（会回退本机进度）。
- **P0-5** 图片收藏：JSON 展开为 `(id,ep,page)` 行，`cover=''`，`INSERT OR IGNORE`，统计跨源冲突；写入后触发图片收藏页刷新。
- **P0-6** Cookie：接受 `cookie.db`，校验为有效 SQLite 且含 `cookies` 表，分发到 **5** 个目标（新增 Pixiv）。
- **P0-7** 账号：复用 `_importComicSources` 逻辑，**不写 `.js`**；字段适配**统一口径**——仅当 JSON 与 Pica 形态逐项吻合时才补字段，否则原样写入 + warning，**绝不无条件伪造 `token='logged_in'`**（见 §6.7）。
- **P0-8** 逐生态成败汇总写入 `details`/`warnings`，单生态失败不中断其它生态。
- **P0-9** UI 扩展名分派 + 文案（4 处）＋ 测试同步（1 处）。
- **P0-10** 新增 `test/user_data_transfer_venera_test.dart`。
- **P0-11** 自定义源显示名：让「自定-XXX」能在**收藏页与历史页**正确显示。**必须与 P0 同步完成**（否则验收第 7.2 条第 1 项「非内置源显示自定-XXX」不成立）。实现见 §6.12。**不含已下载页**——本计划不导入已下载数据，已下载的来源名走落库 `sourceName`（`download_model.dart:1209-1210`），无需改代码。

### P1（应完成，提升可用性）

- **P1-1** 导入结果中报告「未知源」「type 0 歧义跳过」「图片收藏跨源冲突」的数量。
- **P1-2** `.venera` 包内 `comic_source/*.js` 的 `name` 字段解析（用于「自定-源名」展示更友好的中文名；key 目录构建已在 P0-1）。

### P2（可选，不强求）

- **P2-1** 导入前预览：解析后先展示「将导入 N 个收藏夹 / M 条收藏 / K 条历史 / J 条图片收藏」，用户确认后落库。
- **P2-2** `syncdata.json` 与 `appdata.json` 同时存在时优先 `appdata.json` 并记 warning。

---

## 5. 不执行的内容

1. **已下载目录扫描 / `download.db` 重建** —— 另立计划（60 号文档 §11）。
2. **在线反搜 / 标题相似度匹配** —— 另立计划（60 号文档 §18）。
3. **设置导入** —— 用户明确不导；venera `appdata.json` 是对象格式，现有 `_importSettings` 会走「跳过」分支（`user_data_transfer.dart:948-952`），保留该行为，不新增设置槽。
4. **桌面端直读 venera 数据目录** —— 用户明确不做。
5. **`local.db` 解析 / 已下载元数据补全** —— 不在包内，另议。
6. **`syncdata.json` 的搜索历史导入** —— 搜索历史属 B 组「有对应但不宜搬」（60 号 §6），本计划不处理。
7. **收藏夹网络同步 `folder_sync`** —— 两仓语义不同且本仓该表已废弃，不搬。
8. **venera 的 `chapter_group`（章节分组）** —— 本仓 history 无此列，丢弃。
9. **venera 的 `.js` 源脚本落盘** —— 本仓不能运行 JS 源，禁止把 `.js` 写入 `comic_source/`。

---

## 6. 具体执行步骤

### 6.1 新增转换层：`lib/foundation/user_data_transfer_venera.dart`

**职责**：纯函数 + 后台 isolate，输入 zip 字节，输出本仓形状的中间数据；**不打开任何本仓业务数据库、不写任何用户可见文件**。
> 精确边界：解析 `history.db`/`local_favorite.db` 需要把字节落到一个**临时文件**再只读打开（`package:sqlite3` 只能打开文件路径）。临时文件必须写在 `Directory.systemTemp.createTemp('pk_venera_import_')`，并在 `finally` 中 `delete(recursive: true)`；删除失败只记 warning，不影响结果。**不得**写在 `App.dataPath` 或下载根，避免与固定槽锁的 `.__picakeep_import__` 冲突。

```dart
// 建议的公开面（具体命名可由实现微调，但职责边界不得变）
class VeneraPackage {
  final List<VeneraFolder> folders;          // 收藏夹 + 条目
  final List<VeneraHistoryRow> histories;
  final List<VeneraImageFavoriteRow> imageFavorites;
  final Uint8List? cookieBytes;              // 原始 cookie.db 字节
  final Map<String, Uint8List> sourceData;   // comic_source/*.data（不含 .js）
  final List<String> sourceKeys;             // 从 .js/.data 文件名收集到的 key 候选
  final List<String> warnings;
}

Future<VeneraPackage> decodeVeneraPackage(Uint8List bytes);
```

**必须实现的解析点**：

1. **zip 解码**：复用 `_decodeArchive` 的能力（`Isolate.run` + `ZipDecoder`），但**单独实现**在转换层，避免把 `user_data_transfer.dart` 的 private 方法暴露。
2. **键名归一**：`cookie.db` → 内部 `cookieBytes`；`appdata.json`/`syncdata.json` → 内部 settings 字节；`history.db`、`local_favorite.db` 直接识别；`comic_source/*` 保留相对路径。
3. **未知键**：记录到 `warnings`（如 `*.js`、`syncdata.json`、未知文件），不要静默丢弃。
4. **SQLite 读取**：用 `sqlite3.open` **只读**打开临时落盘的库（参照 `_probeLegacyFolderNames` 的 Windows DLL override 写法，`user_data_transfer.dart:819-872`）。
5. **容错**：单表解析失败 → 记 warning，该生态为空，不抛整体异常；zip 本身无法解码 → 抛错（整体失败）。
6. **路径安全（zip-slip）**：所有 `comic_source/*` 条目必须校验——只接受 `comic_source/<单段文件名>`；
   拒绝含 `..`、`/`、`\`、绝对路径或空名的条目，记 warning 并跳过。**任何情况下不得把包内路径直接拼进 `App.dataPath` 写入。**

### 6.2 源标识（type）转换算法

**输入**：venera 的 `type` 值（int）+ 表类别（收藏 / 历史）+ 源 key 目录。
**输出**：本仓 `type` int。

```text
1. 若 type ∈ {0,1,2,3,4,5,6}：按「旧映射」查表（两张表不同！）
   - 收藏表：0→picacg, 1→ehentai, 2→jm, 3→hitomi, 4→wnacg, 6→nhentai（**无 5**）
   - 历史表：0→picacg, 1→ehentai, 2→jm, 3→hitomi, 4→wnacg, 5→nhentai（**无 6**）
   - ⚠️ type=0 且 cover/cover_path 不是 http(s) 开头 → 判为「本地漫画」跳过（见 §9.4 歧义处理）
   - ⚠️ 若值落在上述集合但该表无此项（收藏遇 5、历史遇 6）→ **不猜、不静默落 custom**：
     跳过该行 + `warnings` 计数「未知旧 type=X（表=收藏/历史），已跳过 N 条」
2. 否则：把 type 当作 hashCode，去「源 key 目录」里逐个比对 key.hashCode
3. 命中内置 6 源：
   - 收藏：picacg→0, ehentai→1, jm→2, komiic→8, nhentai→6, pixiv→9
   - 历史：picacg→0, ehentai→1, jm→2, nhentai→5, pixiv→8, komiic→**'Komiic'.hashCode**
     （本仓历史侧既有 Komiic 就是用大写 `'Komiic'.hashCode`，见 `lib/pages/online_comic/komiic_comic_page_v2.dart:222-227`；
     写成小写 `'komiic'.hashCode` 会让历史来源显示 other、且与既有 Komiic 历史不同源）
4. 命中非内置源（hitomi/wnacg/copy_manga/baozi/ikmmh/任意）：`custom_<key>` → `'custom_<key>'.hashCode`
5. 彻底无法识别（既不在旧映射、hashCode 也不在源 key 目录）：**跳过该行 + warning 计数**，
   不要生成 `custom_venera_unknown_<n>` 这类无意义标识（会让 UI 出现无法解释的来源）
6. collision 检查：若第 4 步得到的 hashCode 与本仓已知枚举值（0/1/2/3/4/6/7/8/9）相同，
   改用 `custom_<key>_2` 再算一次
```

**源 key 目录的构建（属 P0-1，不是 P1）**：
- 扫描 zip 内 `comic_source/*.js` 与 `comic_source/*.data` 的文件名；
- 对 `.js`：正则提取 `key`/`name`（venera 的 `parse` 从 JS 里取 `key`，`venera/lib/foundation/comic_source/parser.dart:59-84`）；
- 对 `.data`：文件名即 key（`<key>.data`）；
- 合并成 `List<String>`；`key.hashCode` 用**运行时重算**，不写死数值（`String.hashCode` 跨 SDK 版本不保证一致）。

**为什么这样做**：venera 的 `type` 列就是 `sourceKey.hashCode`（`venera/lib/foundation/comic_type.dart:32-38`），而本仓内置源的枚举与 hashCode 是两套；只有先还原出 key 字符串，才能正确映射内置源并生成 `custom_` 标识。

### 6.3 收藏导入

```
for each folder in package.folders:
   1. 校验夹名：跳过空名/纯空白/`sqlite_` 前缀/保留名（folder_sync/folder_order/folder_meta）
   2. 若本仓已存在同名夹 → 复用（不重建、不改序）
      否则 → LocalFavoriteGroupService.instance.createFolder(name)
             捕获 LocalFavoriteGroupNameConflictException → 记 warning 后复用
   3. 构造 FavoriteItem：
      - target ← venera.id
      - name/author/tags/cover_path/time 原样
      - type ← §6.2 结果
      - 跳过 type 无法识别的行（记 warning）
   4. 按 display_order 升序排序
   5. LocalFavoriteGroupService.instance.addComicsToFoldersAsync([name], items)
      ⚠️ 必须单夹单次调用；不要一次传多夹（内部是笛卡尔积）
   6. 仅对**新建**的夹写序：`updateOrder(新建夹名列表，按 venera folder_order 的相对顺序)`
      —— 不要把复用的夹一起传进去，否则会改掉用户既有的收藏夹排序
```

**注意**：
- 收藏的 `time` 是文本 `YYYY-MM-DD HH:MM:SS`，本仓 `FavoriteItem.time` 也是同格式字符串，**直接搬**；
- `translated_tags` 丢弃（本仓收藏表无此列）；
- 重复导入：`addComicsToFoldersAsync` 内部按 `(target,type)` 判 `alreadyPresent`，幂等；
- 不允许直接 `INSERT INTO` 收藏夹表（§9.3 有原因）。

### 6.4 历史导入

```
1. 打开 history.db（只读），读 history 表全部行
2. 对每行：
   - target ← venera.id
   - ep/page ← 同值搬（0 保持 0）
   - readEpisode：按 ',' 切分 → 每项若含 '-' 取最后一段 → 得到纯数字集合 → 用 ',' 重新连接
   - max_page：包内有值时用包内值；包内为空时保留本仓同 target 的既有值
   - type ← §6.2 结果（历史表映射）
   - chapter_group 丢弃
3. 在 HistoryManager 的数据库句柄上开单事务，**逐行条件写**（禁止整行 `INSERT OR REPLACE`）：
   a. `SELECT target, time, ep, page, readEpisode, max_page FROM history WHERE target = ?`
   b. 本机**无**该行 → `INSERT`（ep/page 同值、readEpisode 并集、max_page 空则不留）
   c. 本机**有**该行：
      - 若包内 `time` **早于**本机 `time` → **保留本机行不动**（用户在本仓读得更新，不能被旧包回退）
      - 若包内 `time` **不早于**本机 → 更新进度字段：`ep = 包内ep`、`page = 包内page`、
        `readEpisode = 本机集合 ∪ 包内集合`、`max_page = 包内max_page 非空 ? 包内值 : 本机值`（用 `COALESCE` 或先读后写）、`time/type/cover/title/subtitle` 按包内
   d. 绝不写 `NULL` 覆盖 `max_page`（用 `COALESCE(?, max_page)`）
4. 提交后调用 `HistoryManager` 的变更通知（参照现有 `notifyListeners` 调用点）
5. 封面属主同步：若本仓有 `synchronizeHistoryCoverOwners` 之类的入口，按既有导入后的做法调用
```

**为什么不能用 `addHistory`**：它已存在时只改 `time`，不覆盖进度（`history.dart:550-575`）；**也不能用 `saveReadHistory`**：它不 INSERT（`:634-654`）。必须自建批量 upsert。

### 6.5 图片收藏导入

```
1. 读 venera image_favorites 全部行（一作品一行）
2. 对每行 jsonDecode(image_favorites_ep)：
   for epObj:
      ep = epObj['ep'] == 0 ? 1 : epObj['ep']     // 同 venera data.dart:226 口径
      for img in epObj['imageFavorites']:
         page = img['page']                        // 1-based，同值搬
         if page <= 0: 跳过
         构造行：
           id    = row.id
           title = row.title
           cover = ''                              // 空串合法；UI 显示占位图
           ep    = ep
           page  = page
           other = jsonEncode({
             'sourceKey': <§6.2 还原出的 key>,
             'imageKey': img['imageKey'] ?? '',
             'eid': epObj['eid'] ?? '',
             'epName': epObj['epName'] ?? '',
             'author': row.author ?? '',
             'maxPage': epObj['maxPage'] ?? 1,
             'veneraImport': true,
           })
3. **写入句柄**：`HistoryManager().database`（`image_favorites` 与 `history` 同库）；在单事务内批量执行
   `INSERT OR IGNORE INTO image_favorites(id,title,cover,ep,page,other) VALUES (...)`
   —— 用 `IGNORE` 而不是 `REPLACE`：避免覆盖用户在本仓已收藏的同位置图片的 `cover` 路径
4. **刷新通知**：`ImageFavoriteManager._notifyUpdated` 是私有方法；需在 `ImageFavoriteManager` 上新增一个公开的
   `notifyImported()`（或复用其内部 `StateController.findOrNull<SimpleController>(tag: 'image_favorites_page')?.update()`
   与 `'me_page'` 的同一套通知），否则导入后图片收藏页不会刷新。**这是 P0 要求，不能省略。**
5. 统计 `conflictCount = 尝试插入行数 - 实际新增行数`，写入 details
```

**`cover=''` 的依据**：
- 本仓 `image_favorites.cover` 是 `TEXT NOT NULL`，空串满足约束；
- `lib/pages/image_favorites.dart` 的 `ImageFavoriteTile.build` 对 `imagePath.isEmpty` 有明确占位分支（注释写「may come from old migration data」）；
- 先例：`lib/foundation/remote_library_data_source.dart:533` 远端收藏转本地时同样写空串；
- 真实路径回填依赖「已下载导入」计划（另立），本计划**不做**，并在 `other` 里留 `veneraImport:true` 供后续扫描识别。

### 6.6 Cookie 导入

```
1. 若包内无 cookie.db → details 记「跳过 cookie」
2. 校验：字节是有效 SQLite 头 且 含 cookies 表
   失败 → warnings 记「cookie.db 无效，已跳过」，不中断
3. 分发到 5 个目标（覆盖写）：
   - <dataPath>/cookies.db
   - <dataPath>/comic_source/eh_cookies.db
   - <dataPath>/comic_source/jm_cookies.db
   - <dataPath>/comic_source/komiic/cookies.db
   - <dataPath>/comic_source/pixiv_cookies.db     ← 现有 _importCookies 缺这一个
4. details 记「cookie（分发到 5 个源库）」
5. 在导入结果 warnings 里提示「登录态需重启应用后生效」（现有 CookieJar 持有长活 Database）
```

### 6.7 账号导入

```
1. 遍历 comic_source/*.data
2. 跳过 *.js（明确不写）
3. 改名映射：Komiic.data → komiic.data
4. 读 JSON：
   - 解析失败 → details 记「跳过 xxx（解析失败）」
   - 顶层是对象 → 继续
5. **字段适配（统一口径，写死一条）**：
   - **判定 Pica 形态**：JSON 顶层同时存在 `account` 与 `name`，且不存在 `dataKey`/`savedAt` 等 JS 源侧特征。
   - **只有判定为 Pica 形态才适配**：`jm` 有 `id` 无 `uid` → 补 `uid`；`nhentai` 有 `account` 无 `token` → 补 `token='logged_in'`、name 缺省 `'Nhentai'`。
   - **不满足判定 → 原样写入，一个字段都不补**，并记 warning：「未识别为 Pica 形态，按原样保存，可能需在对应源重新登录」。
   - **绝不无条件伪造 `token='logged_in'`**（那会造成「界面显示已登录、实际请求全失败」的假象）。
   ⚠️ venera 的 .data 结构由 JS 源自定，与 Pica 约定不同；
      只有在「存在 account/name/id 这些 Pica 特征字段」时才适配，否则原样写入并记 warning
6. 写 <dataPath>/comic_source/<key>.data
7. details 记「账号数据（N 个源）」
```

### 6.8 设置处理（只读、不写）

```
- 取包内 appdata.json（或 syncdata.json）字节
- 直接调用现有 _importSettings({'appdata': bytes}, details, warnings)
  → 对象格式会走「跳过 设置」分支，details 出现标准文案，不写任何设置
- 不调用 _importOriginalProjectCollections（venera 无 blockingKeywords/favoriteTags）
- 不写 settings 文件、不碰 SharedPreferences、不碰设置槽位
```

### 6.9 入口与锁

在 `lib/foundation/user_data_transfer.dart` 中新增（与 `import` 并列）：

```dart
/// 从 venera 的 `.venera` 导出包导入。
static Future<UserDataTransferResult> importVenera(String veneraPath) {
  return runWithOwnedSqliteInputLock(() => _importVeneraLocked(veneraPath));
}
```

`_importVeneraLocked` 的结构：

```text
1. 文件存在检查 → 读字节
2. （在隔离区）`decodeVeneraPackage(bytes)` → `VeneraPackage`；
   **整体失败条件（返回 ok:false）只有两种**：① 不是有效 zip / 无法解码；② 解码后**没有任何已知键**
   （`history.db`、`local_favorite.db`、`cookie.db`、`appdata.json`/`syncdata.json` 全都没有）。
   其它情况（某表损坏、某生态为空、未知键）一律 ok:true + warning，逐生态继续。
3. 预检：recoverOwnedSqliteTempInputs(dataPath, ['history.db', kFavoriteDatabaseFileName])
   —— 复用 import() 里 :607-630 的写法与三档处理
4. 逐生态执行，每个生态独立 try/catch：
   a. 收藏（§6.3）—— 建夹失败/单夹失败 → warning，继续下一夹
   b. 历史（§6.4）—— 失败 → warning，继续
   c. 图片收藏（§6.5）—— 失败 → warning，继续
   d. Cookie（§6.6）—— 失败 → warning，继续
   e. 账号（§6.7）—— 单文件失败 → details 跳过，继续
   f. 设置（§6.8）—— 只读
5. 汇总 details/warnings；返回 ok:true（除非第 1/2 步失败）
```

**禁止**：不要把这个新入口写成 `_importLocked` 的分支（参数语义不同）；不要复用 `_importDatabase` 去合 venera 的三张表（见 §9.3）。

### 6.10 UI 改造

| 文件:行 | 改动 |
|---|---|
| `app_settings.dart:4030` | `const <String>['picadata']` → `const <String>['picadata', 'venera']` |
| `app_settings.dart:4028` | `'选择要导入的 .picadata'` → `'选择要导入的数据包（.picadata / .venera）'` |
| `app_settings.dart:4161-4174` | 副标题同步改为两种扩展名 |
| `app_settings.dart:4053-4080` | `_runImport` 增加 `kind` 参数或按 `path` 后缀分派：`.venera` → `UserDataTransfer.importVenera`，其余 → `UserDataTransfer.import` |
| `app_settings.dart:4041-4050` | 桌面分支取到 path 后同样按后缀分派（当前无过滤，天然兼容） |
| `test/user_data_export_modes_ui_test.dart:176-177` | 断言改为 `['picadata','venera']`、标题断言同步 |

**成功提示**：`.venera` 导入成功后应显示「venera 数据已导入」类文案，不要沿用「设置已生效」（因为设置没导）。

### 6.11 测试

新增 `test/user_data_transfer_venera_test.dart`，仿 `test/user_data_transfer_test.dart` 的真实 sqlite 夹具：

| 用例 | 断言要点 |
|---|---|
| T1 包解析 | 平铺 zip、`cookie.db`/`appdata.json` 归一、未知键进 warnings |
| T2 收藏夹 + 收藏 | 夹被创建；条目 `target` 正确；`display_order` 保序；`time` 原样；重复导入不重复 |
| T3 type 映射（收藏） | 旧值 0/1/2/3/4/6 与 hashCode 两种输入都映射正确；非内置源 → `custom_<key>`；**type=0 且 cover 非 http → 跳过 + warning；type=0 且 cover 是 http → picacg**；**收藏表遇旧值 5 → 跳过 + warning** |
| T4 type 映射（历史） | 旧值 5 → nhentai；与收藏表的 6 区分；**历史侧 komiic 断言等于 `'Komiic'.hashCode`（大写）**；**历史表遇旧值 6 → 跳过 + warning** |
| T5 历史 | `ep/page` **同值**（含 0 保持 0）；`readEpisode` 的 `"组-章"` 转纯数字；`chapter_group` 丢弃 |
| T6 图片收藏 | 一作品多 ep 多图 → 多行；`cover == ''`；`page` 同值；跨源 PK 冲突被 IGNORE 且计数正确 |
| T7 Cookie | 分发到 5 个目标（含 pixiv）；无效 db → warning 且不写 |
| T8 账号 | `.js` 不写；`Komiic.data → komiic.data`；Pica 形态适配；**venera 形态（含 dataKey/savedAt 或字段不吻合）不补 token、原样写入 + warning** |
| T9 设置 | 对象格式 appdata → 走跳过分支；导入后 settings 文件字节不变 |
| T10 失败隔离 | **必须用故障注入点**（如让 cookie 字节非法、让某夹名非法、让某表损坏）制造单个生态失败，断言其它生态仍成功、返回 ok:true + warning；**不允许只跑正常路径就声称隔离成立**（假绿） |
| T11 损坏包 | 非 zip → ok:false；**空 zip（无任何条目）→ ok:false**；**zip 有内容但无任何已知键 → ok:false（与 §6.9 的失败条件一致）** |
| T12 幂等 | 同一包连导两次，收藏/历史/图片收藏数量不增；**且「本机已读到更后面，再导旧包时进度不回退」** |

### 6.12 自定义源显示名（P0-11，必须与 P0 同步完成）

**问题**：`_favoriteSourceDisplayName`（`lib/foundation/local_favorites.dart:119-136`）不认 `custom_` 前缀 → 收藏侧显示 "Other"；`HistoryType.name`（`lib/foundation/history.dart:141-154`）同样不认 → 历史侧显示 "other"（**但 `name` 不能直接改，原因见下**）。**验收 §7.2 第 1 条要求非内置源显示「自定-XXX」，所以这是 P0，不是 P1。**

**关键约束（复审发现，必须遵守）：`HistoryType.name` 不是纯展示函数，它被当 source key 用。**

- `lib/foundation/history_cover_resolver.dart:20-22`：`final source = item.type.name == 'other' ? comicSourceForHistory(item)?.key : item.type.name;` → 直接作为 `CoverIdentity.fromSource(source, ...)` 的 source。
- `lib/tools/history_cover.dart:15-26` 注释明确：「已知 `HistoryType` 与 `ComicSource.key` 的对应关系……这些类型用的是固定编号」——即 `name` 承载的是**源 key 语义**。
- **因此绝不能把 `HistoryType.name` 改成中文显示名**：否则历史封面 identity 会变成「自定-Hitomi」，封面关联断裂；且 `== 'other'` 的兜底分支会翻转。

同时，两个函数都是**同步纯函数**（build 路径），不能做文件 IO。

**定稿方案（唯一方案）**：

```text
1. 新增 <App.dataPath>/custom_source_names.json：
   {"<type int>": "自定-Hitomi", ...}       // 键用 int type，与读侧一致
   —— 只存「导入写入的已知 type → 显示名」；文件不存在视为空表
   —— **写入的 key 必须是 §6.2 步骤 6 collision 处理后的最终 type**：
      例如撞车后改用了 `custom_<key>_2`，就写 `'custom_<key>_2'.hashCode`，
      不能写原始 `'custom_<key>'.hashCode`；显示名仍取原始 venera key 对应的中文名
   —— 这样读侧 `containsKey(type)` 才能与落库 type 精确对上，不会出现「有注册表但显示不出来」
2. 进程内缓存：
   final Map<int, String> customSourceDisplayNames = <int, String>{};
3. 启动时（与其它 dataPath 读取同批，main.dart 的 _initializeApplication 一类入口）加载一次；
   加载失败 → 空表 + 日志，不阻塞启动
4. 导入时：先更新内存 Map，再写文件（写失败 → warning，内存仍生效，本次会话显示正常）
5. 读侧改法（只查内存 Map，无 IO）：
   a. 收藏侧（安全，纯展示）：local_favorites.dart:119-136 _favoriteSourceDisplayName 增加：
      if (customSourceDisplayNames.containsKey(type)) return customSourceDisplayNames[type]!;
   b. 历史侧（不能动 name）：
      在 HistoryType 上新增 String get displayName =>
          customSourceDisplayNames[value] ?? name;
      只把「展示」调用点 history_page.dart:99 从 item.type.name 改为 item.type.displayName；
      其它把 name 当 sourceKey 的调用点（history_cover_resolver.dart:20-22、
      local_search_cover.dart:113、local_search_data_source.dart:151）一律不动
6. 存量数据：注册表里没有的 type → 仍走原逻辑。注意既有 copy_manga/Komiic/ikmmh/baozi
   本来就已显示中文名（local_favorites.dart:119-136 的 switch），本次不改变它们
```

**必须补的回归**：
- 构造一条**不在已知四项**（`copy_manga`/`Komiic`/`ikmmh`/`baozi`）里的 `custom_xxx` 收藏，断言导入前后显示名都不变（仍为 "Other"）；
- 构造一条既有 `custom_xxx` 历史，断言导入前后 `displayName` 不变，且 `name` 始终返回原 key（不被中文污染）；
- 断言 `resolveHistoryCover` 对导入产生的历史仍能得到正确的 `CoverIdentity`（source 是 key，不是「自定-XXX」）。

**「自定-源名」的中文名映射**（导入时写入注册表）：

| veneraKey | 写入的显示名 |
|---|---|
| `hitomi` | 自定-Hitomi |
| `wnacg` | 自定-绅士漫画 |
| `copy_manga` | 自定-拷贝漫画 |
| `baozi` | 自定-包子漫画 |
| `ikmmh` | 自定-爱看漫 |
| 其它任意 key | 自定-<原 key>（不翻译） |

---

## 7. 验收标准

### 7.1 自动化

1. `flutter test test/user_data_transfer_venera_test.dart` **全绿**（T1~T12）。
2. `flutter test test/user_data_transfer_test.dart` **全绿**（现有 `.picadata` 行为不回归）。
3. `flutter test test/user_data_export_modes_ui_test.dart` **全绿**（扩展名与文案断言已更新）。
4. `flutter test test/settings_layout_import_test.dart` **全绿**（设置无副作用）。
5. `dart analyze <触碰的 .dart 文件...>` 0 新增告警（口径：**触碰文件 0 新增**，不要求全仓 0）。注意 `flutter analyze` 只接目录、不能按文件过滤，验收必须用 `dart analyze` 逐文件跑，否则不可复跑。
6. 现有 `test/local_favorite_group_import_durability_test.dart` **全绿**（收藏写入未破坏 durable 契约）。
7. 现有 `test/user_data_transfer_platform_test.dart` **全绿**（分派逻辑无回归）。

### 7.2 行为验收（可复跑的手工步骤）

1. 用一份真实 `.venera` 包（或按 §6.11 夹具构造的等价包）走 UI 导入：
   - 收藏页出现预期收藏夹与条目，来源显示正确（内置源显示原名，非内置显示「自定-XXX」）；
   - 历史页出现预期条目，进度与包内一致（**抽 3 条手工核对 ep/page 数值相等**）；
   - 图片收藏页出现预期条目，未命中真实路径的显示占位图而非崩溃；
   - 导入结果弹窗逐生态列出「收藏 N 夹 / M 条、历史 K 条、图片收藏 J 条、cookie、账号」。
2. 同一包再导一次：数量不翻倍，无重复夹。
3. 导入过程中断（如某表损坏）：其它生态仍导入成功，结果里有明确 warning。
4. 现有 `.picadata` 导入仍可用（回归）。

### 7.3 不验收（本计划范围外）

- 已下载目录扫描、在线反搜、设置迁移、桌面直读。

---

## 8. 风险或注意事项

| # | 风险 | 后果 | 缓解 |
|---|---|---|---|
| R1 | **误用 `mergeSqliteDatabases` 直合 venera 三表** | 收藏/history 插入 `target=NULL` 垃圾行；image_favorites `NOT NULL` 失败整体回滚 | 强制走 §6.1 专用转换器；在 §9.3 记明原因；审查时核对 |
| R2 | **直写收藏夹表** | 绕过组 binding / 徽标缓存 / 封面属主 / journal；重启 `pruneMissingBindings` 只删不补 | 只允许 `LocalFavoriteGroupService.createFolder` + `addComicsToFoldersAsync`；禁止 `INSERT INTO` |
| R3 | **`addComicsToFoldersAsync` 的笛卡尔积** | N 夹 × M 条会重复插入 N×M 次 | 每个夹单独调用一次（`local_favorites_comics.dart:140-187`） |
| R4 | **`ep/page` 误做 ±1** | 整体差 1 章/页 | §3.5 已纠正为同值搬；审查时若见 `-1`/`+1` 判 must-fix |
| R5 | **`type=0` 歧义**（venera local 与旧 picacg 都是 0） | 本地漫画被误当 PicACG 收藏，点开 404 | §6.2 步骤 1 的 cover 协议判定；无法判定时跳过 + warning |
| R6 | **`String.hashCode` 跨 SDK 版本变化** | 自定义源 type 对不上 | 运行时用包内 key 重算，不写死数值；`custom_` 前缀本身就是字符串 key，天然稳 |
| R7 | **账号 `.data` 结构误判** | 伪造 `token='logged_in'` 造成「假登录」，实际请求全 401 | 只在存在 Pica 特征字段时适配；否则原样 + warning |
| R8 | **Cookie 覆盖活动数据库** | 本仓 `CookieJarSql` 持有长活句柄，覆盖可能读到旧页/损坏 | 沿用现有 `.picadata` 的做法（覆盖 + 提示重启）；不新增热重载 |
| R9 | **无整体事务** | 中途失败会留下部分导入结果 | 逐生态 try/catch + 幂等设计；结果里明确「哪些成功、哪些失败」；文档写明不具备跨库原子性 |
| R10 | **图片收藏 `cover=''`** | 用户看到占位图，可能误以为数据坏了 | `other.veneraImport=true` 标记；导入结果提示「图片路径需后续扫描补齐」 |
| R11 | **收藏夹名非法/保留名** | `createFolder` 抛异常中断整个收藏生态 | 预校验（空名/空白/`sqlite_`/保留名）→ 跳过 + warning；单夹失败不中断其它夹 |
| R12 | **未知源大量出现** | 用户看到一堆「自定-xxx」 | 导入结果统计「N 条来自本应用未内置的源」；60 号 §13 已有源对照说明 |
| R13 | **工作区未提交改动**（审查时 8 项 / 4 个 lib；写作时曾为 54 项） | 执行时误伤别人的改动 | 执行前 `git status` 以实际状态为准；禁止 checkout/stash/reset/clean；只用精确文本锚点编辑 |
| R14 | **构建约束** | 违反项目规则 | 只跑 `flutter test` / `dart analyze <files>`，不做 release 构建、不安装、不卸载 |
| R15 | **zip-slip**：包内 `comic_source/../../x.data` 之类路径逃逸 | 写到 `App.dataPath` 之外，覆盖任意文件 | §6.1 解析点 6 的 basename 校验；拒绝含 `..`/分隔符/绝对路径的条目并记 warning |
| R16 | **历史进度被旧包回退** | 用户在本仓读到更后面，重导旧包后进度倒退 | §6.4 的条件写（包内 `time` 早于本机则不动）；T12 专项用例 |
| R17 | **自定义源显示名影响存量数据** | 既有 `custom_xxx` 从 "Other" 变成「自定-xxx」 | §6.12 用「注册表」而非静态映射；只对导入写入的 key 生效；补存量回归 |

---

## 9. 诊断思路与关键结论

### 9.1 为什么新增独立入口而不是扩展现有 `import()`

`import()` 的语义是「`.picadata` 包」：键名（`settings`/`cookies.db`/`appdata`）、表结构、合并方式都按 Pica 系约定写死。venera 包虽然也是 zip，但三张核心表结构完全不同，强行塞进 `_importLocked` 会让一条链上出现两套语义分支，后续不可维护。独立入口 + 独立转换层，边界清晰、可单测。

### 9.2 为什么转换层不写库

转换是纯函数（字节 → 中间模型），可以在 isolate 里跑、可以单测、可以预览（P2-1）；写库必须留在 `user_data_transfer.dart` 内复用锁与 recovery。这样「解析错误」和「写入错误」可以被分别定位。

### 9.3 被否决的方案：直接用 `mergeSqliteDatabases` 合并

**否决理由**（实测/代码取证）：

- venera 收藏夹表主键列是 `id`，本仓是 `target` → 列交集里没有 `target` → 插入的行 `target` 为 NULL（SQLite 的 TEXT PRIMARY KEY 允许 NULL）→ 这些行在 UI 上永远查不到、删不掉；
- venera `image_favorites` 没有 `cover` 列，本仓该列 `NOT NULL` → 直接抛 `NOT NULL constraint failed`；
- venera `history` 主键 `id` vs 本仓 `target` → 同上，插入 NULL 主键行；
- 列交集还会把 `chapter_group`、`translated_tags` 等列静默丢弃，看似「成功」实则语义残缺。

**结论**：三张表**全部**必须走专用转换器；只有「转换后生成的、已是本仓列名与主键形状的中间库」才允许用 `mergeSqliteDatabase`。

### 9.4 `type=0` 歧义的处理依据

venera 的 `ComicType.local = ComicType(0)`（`venera/lib/foundation/comic_type.dart:30`），而旧包映射里 `0` 又是 `picacg`。因此不能只看数值。

采用的判定协议：
- 若 `type == 0` 且该行的 `cover`/`cover_path` 是 `http://`/`https://` 开头 → 视为旧包 PicACG；
- 若 `type == 0` 且不是 http（本地路径/空）→ 视为 venera 本地漫画条目，**跳过并记 warning**（本仓本地漫画走独立体系，不能当在线收藏）；
- 若无法判定 → 跳过 + warning，不猜。

### 9.5 被证伪的错误假设（务必防再犯）

**假设**：「本仓 `history.ep/page` 是 0-based，venera 是 1-based，所以要减 1」。

**证伪**：本仓 `ep/page` 是 **1-based**，`0` 只是「从头/未读」哨兵。

证据：
- `lib/pages/reader/reading_logic.dart:572-573` 注释「当前的章节位置, 从1开始」；
- `lib/pages/reader/comic_reading_page.dart:295-311`：首页 `ep=0/page=0`，否则 `h.ep = logic.order; h.page = logic.index`；
- `lib/foundation/history_open_mode.dart:83-88`：`item.page > 0 ? item.page : 1`；
- `venera/lib/foundation/history.dart:55-59` 同样 1-based。

**根因**：把 `lib/foundation/online_download_manager.dart:276` 的「All indexes stay zero based」错当成了 history 表语义——那说的是**下载器内部数组索引**。

**结论**：**同值直接搬，不做 ±1**。审查时若发现计划/代码里有字段级 `-1`/`+1`，按 must-fix 处理。

### 9.6 被否决的方案：一次 `addComicsToFoldersAsync` 传所有夹

`local_favorites_comics.dart:140-187` 的实现是 `for (folder in targets) { for (item in unique) }`，即**笛卡尔积**。若一次传 5 个夹 + 100 条，会写 500 条（每条被写进所有夹）。必须**每夹单独调用**。

### 9.7 为什么图片收藏用 `INSERT OR IGNORE` 而不是 `REPLACE`

`REPLACE` 会用包内的空 `cover` 覆盖掉用户在本仓已收藏同一张图时可能已存在的真实图片路径。`IGNORE` 保留本仓既有行，只补缺失行；冲突数进 details 供用户知情。

### 9.8 为什么账号不做无条件 `_adaptSourceData`

`_adaptSourceData` 的 `jm`/`nhentai` 分支会**伪造** `token='logged_in'` 等 Pica 约定的字段。venera 的 `.data` 由 JS 源自定义（`venera/doc/js_api.md` 的 `saveData(dataKey, data)`），结构未必是 `{account,name,id}`。无条件套用会造出「界面显示已登录、实际请求全失败」的假象。因此只在识别到 Pica 特征字段时才适配。

### 9.9 被否决的方案：历史整行 `INSERT OR REPLACE`

**否决理由**：整行 REPLACE 会用包内的 `ep/page/readEpisode` 覆盖本机值。用户在本仓读到第 10 章、重新导入一个月前的旧包，进度会被回退到第 5 章，而且没有任何提示。

注意这里有一个**容易忽略的历史设计**：`addHistory`（`history.dart:550-575`）刻意「已存在只更新 `time`」，正是为了避免覆盖进度；但它**不能直接用于导入**——它不覆盖进度，也就意味着导入的新进度进不来。`saveReadHistory`（`:634-654`）又是纯 UPDATE、不 INSERT。两个现成入口各缺一半。

**采用的折中（§6.4 已定稿）**：以 `time` 为水位——包内 `time` **早于**本机则视为旧数据、整行保留；**不早于**本机才更新进度，且 `readEpisode` 取并集、`max_page` 空时保留本机。这样既能把新进度导进来，又不会用旧包回退。

### 9.10 为什么「源 key 目录」必须是 P0

venera 的 `type` 列存的是 `sourceKey.hashCode`（`venera/lib/foundation/comic_type.dart:32-38`），**不是可读的 key 字符串**。要判断某个 `type` 属于 picacg 还是 hitomi，唯一可靠的办法是：先从包内 `comic_source/*.js`/`*.data` 还原出候选 key 列表，再逐个算 `key.hashCode` 比对。

如果源 key 目录排在 P1，那么 P0 的 type 映射在**真实包**上（type 全是 hashCode）根本走不通——只有旧包（type 是 0~6 枚举）能工作。这是依赖倒置，已修正：目录构建并入 P0-1。

---

## 10. 执行约束

执行 AI 必须遵守：

- 只执行本计划明确列出的范围；如遇到影响结果的不确定点、计划与项目冲突，或涉及破坏性/高风险操作，必须先向用户确认。
- 执行前先将顶部状态改为“执行中”，并更新“最后修改时间”。
- 执行前提炼本计划的核心目标与产品语义；涉及多模式、多角色、多数据源或多状态分支时，必须明确读取来源、操作目标、保存位置和失败处理。
- 执行时按用户可见的完整工作流验收，不能只改或只测单个接口、组件、按钮。
- 执行完成前按验收标准逐条自查；只完成部分能力时，不得标记为已完成。
- 不得删除、覆盖或重写本计划原文；执行结果只能按“执行者 + 时间”追加到文档末尾的“执行结果回写”区。
- 回写时必须同步更新顶部状态与“最后修改时间”：全部完成为“已完成”，仅部分完成或执行失败为“部分完成”，用户取消或明确不再执行为“已废弃”。
- 回写分事实层与经验层。事实层每次必填：验收/测试流程、实际完成内容、本轮执行边界（覆盖了什么 + 明确未覆盖什么及原因）、过程概述、是否遇到问题、未完成事项、相关文件/结果位置。
- 经验层按触发条件填，本轮真涉及即必填，未涉及标“本轮无”，不得整体省略：架构决策与理由（含被否决方案）、接口/行为契约、根因推理链（遇到问题时）、踩坑与“不要再走的路”、技术约束/铁律（标来源强度）、模块职责演变、残余风险/未验证假设。
- 失败或部分完成后的修复应另开新计划，不修改本计划原文。

### 项目硬约束（本项目附加）

- **构建限制**：应用构建只允许 `debug` 和 `profile` 模式。禁止 `flutter build ... --release`、禁止等价 release 构建命令；禁止带 `release` 模式的安装辅助工具或脚本；不得运行 `adb uninstall`、不得以卸载作为安装准备；安装 debug/profile 包必须保留用户数据。本计划的验证只需 `flutter test` 与 `flutter analyze`，不需要构建与安装。
- **工作区基线**：写作时 54 项未提交改动（17 个 `lib/` 源码、20 个 `docs/`）；**审查时已变为 HEAD `846c634`、8 项改动（4 个 lib）**。执行前必须重新 `git status` 并以实际状态为准。执行时**不得** `git checkout -- <file>`、`git restore`、`git reset --hard`、`git stash drop`、`git clean -fd`；不得覆盖他人未提交改动；按精确文本锚点编辑，不用按行号范围批量删除。
- **设置槽位**：新增设置项必须走 `lib/foundation/settings_layout_map.dart` 的取号规则（当前 231 槽、版本槽 226、扩展段 227..230 已占用）。本计划**不新增设置槽**；若执行中发现必须新增，先停下向用户确认。
- **依赖与公共接口**：不新增依赖；不改现有公共 API 签名；不改默认值；不改既有序列化格式与磁盘布局。
  - **显式豁免 1**：本计划新增的辅助文件 `custom_source_names.json`（源显示名注册表）是**新增**，不修改任何既有格式；
  - **显式豁免 2**：`HistoryType.displayName` 是**只增不改**的新 getter；`HistoryType.name` 的返回值与语义**必须保持原样**（它被 `history_cover_resolver.dart` 当 source key 用）。
- **文件边界**：本计划预计改动的文件（**其余文件禁止改动**）：
  - `lib/foundation/user_data_transfer.dart`（新增 `importVenera` 入口与 `_importVeneraLocked`）
  - 新增 `lib/foundation/user_data_transfer_venera.dart`（解析/转换层）
  - `lib/pages/settings/app_settings.dart`（UI 扩展名分派与文案）
  - 新增 `test/user_data_transfer_venera_test.dart`
  - `test/user_data_export_modes_ui_test.dart`
  - `lib/foundation/local_favorites.dart`（仅 `_favoriteSourceDisplayName` 查注册表）
  - `lib/foundation/history.dart`（**仅新增** `HistoryType.displayName`，不得改 `HistoryType.name`）
  - `lib/pages/history_page.dart`（展示处改用 `displayName`）
  - 启动加载入口（`main.dart` 或 `app.dart` 中加载 `custom_source_names.json` 的那一处）
  - 触碰其它文件前须在回写中说明理由。

---

## 11. 执行结果回写

执行 AI 在完成本计划后，必须在此处写回执行结果，且不得删除或覆盖原计划内容。
若计划被多次执行或多轮反馈，每条结果需带“执行者 + 时间”分隔，依次追加，不覆盖既有记录。

【事实层 · 每次必填】
- 验收/测试流程：
- 实际完成了什么：
- 本轮执行边界：明确写出「本轮覆盖了什么」与「本轮明确未覆盖什么及原因」，不允许留空；无边界限制则写“全量覆盖，无刻意排除”
- 大概执行过程：
- 是否遇到问题（有/无 + 简述）：
- 是否有未完成事项（含暂缓原因）：
- 相关文件或结果位置：

【经验层 · 按触发条件填，触发即必填，未触发标“本轮无”】
- 架构决策与理由：本轮涉及新增基类/模块拆分/引入新机制/否决某方案时填。每条用「选择 X 而非 Y，原因是 Z」；被否决方案与否决理由一并记录。
- 接口/行为契约：本轮涉及跨组件协议（前缀分流、路由优先级、消息结构等）时填。格式「契约描述 | 约束方向（谁必须遵守）| 破坏后的静默失效表现」。
- 根因推理链：上面“是否遇到问题”为“有”时填。按「症状 → 排除假说A的依据 → 排除假说B的依据 → 决定性证据 → 锁定根因」记录；可观测日志特征引用原文或关键词。
- 踩坑与“不要再走的路”：本轮有试过但失败/放弃的路径，或发现隐性约束（库的平台限制、API 非直觉行为、平台差异）时填。每条「❌ 路径X不可行，原因Y，触发条件Z」。
- 技术约束/铁律：本轮归纳出“必须做/禁止做”的强制结论时填。每条标注【来源：踩坑归纳 / 推测待验】以区分强度。
- 模块职责演变：本轮有文件新增/拆分/合并或函数语义变化时填。用表格「文件 | 原职责 | 本轮后职责 | 迁入迁出方向」；新增填“无→当前职责”，删除填“原职责→已删除”。
- 残余风险/未验证假设：本轮有“改了但未真机验证”或“依赖某服务端/平台行为的假设”时填。每条「前提P → 若不成立的后果 → 验证方式（命令或步骤）」。
- 跨轮诊断模式（可选）：本轮验证或强化了某条通用归因规则（如“热重启能恢复→坏的是单例而非Widget”）时填。

---

## 附：主代理兜底说明

本计划由主代理兜底编写：子代理 `plan-venera-package` 连续三次未落盘（其最后一次输出为内部设计与验证总结，但未创建文件），依据《多代理统筹规范》§13.4「三次失败 → 主代理接手写计划/文档；执行兜底需标注并补审」，由主代理接手。

**事实来源**：
- `research-import-framework`（只读调研）：导入链顺序、插入点、UI 改点、测试布局、锁与 recovery；
- `research-data-contracts`（只读调研）：收藏/历史/图片收藏/Cookie/账号写入契约、禁止绕过清单；
- `venera-format-brief`（只读调研）：type 映射、ep/page 基准（并纠正了主代理的错误假设）、image_favorites JSON、appdata 结构；
- `docs/计划/round-01/60-调研-venera导入功能重合对照.md`：生态对照与用户全部决策。

**审查记录**：

**第一轮**（`review-plan-venera`，按《多代理统筹规范》§8.4 七项清单）：结论「需修复」，提出 5 条 must-fix：

1. P0 硬依赖 P1（源 key 目录）→ 已并入 P0-1，并新增 §9.10 说明理由
2. 历史整行 `INSERT OR REPLACE` 会回退进度 → 已改为 §6.4 条件写（time 水位 + 并集 + COALESCE），新增 §9.9 与 R16、T12 专项
3. 历史 komiic 写成小写 `'komiic'.hashCode` → 已改 `'Komiic'.hashCode`，T4 增断言
4. 账号口径矛盾（P0-7 说不伪造、§6.7 却补 token）→ 已统一为「仅 Pica 形态逐项吻合才适配」，T8 增用例
5. 显示名「二选一」未定稿且方案 A 在同步纯函数里不可行 → 已定为 P0-11，明确「进程内 Map + 启动加载」

**第二轮复审**（`recheck-plan-venera`）：5 条 must-fix 全部闭环；但修复本身引入 3 个新问题，均已修复：

6. **`HistoryType.name` 被当 source key 用**（`history_cover_resolver.dart:20-22`），改中文会造成封面 identity 断裂 → **改为不动 `name`，另加 `HistoryType.displayName`**；只改 `history_page.dart:99` 的展示调用；§6.12 已重写，§10 显式豁免
7. §10 未同步 P0-11（漏 `history.dart`/启动加载入口；「不改序列化格式」与新增 `custom_source_names.json` 字面冲突）→ §10 文件边界已补全，并加两条显式豁免
8. §6.12 读取侧缺 type→sourceKey 反查（Map 键为完整 sourceKey，读侧只有 int type）→ **Map 键改为 int type**，与 `_favoriteSourceDisplayName(int type)`/`HistoryType.value` 直接对齐

**第三轮复审**（`recheck2-plan-venera`）：**通过**。3 条新问题全部闭环，未发现功能性回归；另提两个非 must-fix 微调，已采纳：

9. §4 P0-11 误写「已下载页」→ 已删，并说明已下载来源名走落库 `sourceName`（`download_model.dart:1209-1210`），本计划无需改
10. §6.12 未写明注册表 key 必须是 collision 处理后的最终 type → 已补（`custom_<key>_2` 场景）

**最终状态**：三轮独立审查（第一轮 5 条 must-fix、第二轮 3 条新问题、第三轮通过），全部闭环，可交执行。
---

## 12. 执行结果回写（主代理 + 2026-12-05 20:30）

【事实层】

- **验收/测试流程**
  - `flutter test test/user_data_transfer_venera_test.dart` → 8/8
  - `flutter test test/venera_type_mapping_test.dart` → 26/26
  - `flutter test test/venera_import_service_test.dart` → 10/10
  - `flutter test test/user_data_transfer_test.dart` → 113/113（无回归）
  - `flutter test test/user_data_export_modes_ui_test.dart` → 8/8
  - `dart analyze` 全部触碰文件 → 0 issues
- **实际完成了什么**
  - 新增 `lib/foundation/user_data_transfer_venera.dart`（1157 行）：`decodeVeneraPackage(Uint8List)` 解码层 + `VeneraPackage` / `VeneraFolder` / `VeneraFavoriteItem` / `VeneraHistoryRow` / `VeneraImageFavoriteRow`；zip-slip 防护、临时目录隔离、单表降级、source key 收集。
  - 同文件追加 221 行：`mapVeneraFavoriteType` / `mapVeneraHistoryType` / `VeneraTypeMapping`。
  - 新增 `lib/foundation/venera_import_service.dart`（614 行）：5 个生态落库（cookie / 账号 / 收藏 / 历史 / 图片收藏）。
  - `lib/foundation/user_data_transfer.dart` 加 `importVenera` 入口（复用 `runWithOwnedSqliteInputLock`）。
  - `lib/foundation/image_favorites.dart` 加 `notifyImported()`。
  - `lib/pages/settings/app_settings.dart` UI 分派：扩展名 `['picadata','venera']`、标题、`_runImport` 按扩展名分支。
- **本轮执行边界**
  - 覆盖：包内数据导入全链路（解码 → 转换 → 落库 → UI 分派）+ 三个测试文件。
  - 明确未覆盖：已下载扫描、在线反搜、设置导入、桌面直读（计划 §5 已声明另立）。
- **过程概述**：解码层与映射层由子代理分两步完成；落库层因连续 6 次子代理零产出，按《多代理统筹规范》§13.4 由主代理接手实现。
- **是否遇到问题**：有。见经验层「踩坑」。
- **未完成事项**：无（计划范围内）。
- **相关文件**：上述 5 个文件 + 3 个测试文件。

【经验层】

- **架构决策与理由**
  - 选择「新建 `venera_import_service.dart`」而非「在 `_importLocked` 里加分支」：venera 三张库表结构与原项目同名库不同（列名、主键、图片收藏行粒度），合进 `_importDatabase` 会互相污染。
  - 选择「`VeneraImportOutcome` + 调用方转换」而非「服务层直接返回 `UserDataTransferResult`」：后者定义在 `user_data_transfer.dart`，反向依赖会形成循环 import。
  - 图片收藏选择「展开成每图一行 + `INSERT OR IGNORE`」而非 `REPLACE`：`REPLACE` 会把用户已收藏图片的真实 `cover` 路径覆盖成空串。
- **接口/行为契约**
  - `decodeVeneraPackage(Uint8List bytes)`：只接字节不接路径（调用方负责读文件）；只有 zip 整体无法解码才抛 `FormatException`。
  - `mapVeneraHistoryType` 对 `komiic` 必须产出 `'Komiic'.hashCode`（大写）：写成小写会与既有 Komiic 历史不同源。
  - 图片收藏 `ep == 0` 视为第 1 话（venera 口径）。
- **根因推理链**（问题：解码测试 D6 `[1,2,3]` 不抛异常）
  - 症状：期望 `FormatException`，实际返回空 `VeneraPackage`。
  - 排除假说「解码层 try/catch 写漏」：代码里 `ZipDecoder().decodeBytes` 确实包了 try/catch。
  - 决定性证据：`archive 4.0.9` 的 `ZipDirectory.read` 找不到 EOCD 签名时直接 `return`，`ZipDecoder` 返回空 `Archive` 而不抛错。
  - 锁定根因：缺少 zip 魔数前置校验。修复：新增 `_looksLikeZip`（接受 `PK\x03\x04` / `PK\x05\x06` / `PK\x07\x08`），把「不是 zip」与「空 zip」区分开。
- **踩坑与「不要再走的路」**
  - ❌ 让子代理「改 1651 行的 `user_data_transfer.dart` 并集成多生态」连续 6 次零落盘；改成「新建单文件 + 极小接线」后一次成功。
  - ❌ `FilePicker.platform` 是 `late` 字段，测试进程读 getter 直接抛 `LateInitializationError`，不能靠替换它做注入。
  - ❌ venera 的 `cookie.db` 是单数、`_importCookies` 读的是 `cookies.db` 复数，不能复用。
- **技术约束/铁律**
  - 【踩坑归纳】历史导入**禁止**用 `addHistory`（已存在只改 time）和 `saveReadHistory`（不 INSERT），必须自建条件 upsert。
  - 【踩坑归纳】包内 `time` 早于本机时**必须保留本机**，否则旧包会回退用户的新进度。
  - 【踩坑归纳】`CustomDownloadedItem.toJson/fromJson` 是白名单，自定义键不落库 —— 标记类数据要另建表。
- **模块职责演变**
  | 文件 | 原职责 | 本轮后职责 |
  |---|---|---|
  | `user_data_transfer_venera.dart` | 无 | 纯解码 + 类型映射（无副作用） |
  | `venera_import_service.dart` | 无 | venera 包落库执行器 |
  | `image_favorites.dart` | 逐条写 + 逐条通知 | 增加批量导入后的统一通知 |
- **残余风险/未验证假设**
  - `.js` 源 key 的提取正则与 venera 真实 parser 是否完全一致 → 未在真机包上验证 → 用真实 `.venera` 包跑一次 §7.2。
  - 收藏 `tags` 非 JSON 时的逗号兜底 → 同上。

---

## 13. 源标识持久化索引与「导入不丢数据」（2026-12-11）

**性质：修复 + 新增能力**（同主题追加章节，不新开编号）。

### 13.1 问题

用户从 venera 包导入后，收藏条目底行显示成裸数字：

```
2026-12-09 15:00:32 | 823512256      ← 本应显示源名
2026-12-09 15:00:32 | 236897507
```

用真实数据包（`1796496419.venera`，`local_favorite.db`「精灵」夹 115 行）实测，12 个 type 全部是 venera 的 `key.hashCode`：

| venera type | 条数 | 对应源 key |
|---|---|---|
| `264196719` | 1402 | `nhentai` |
| `823512256` | 814 | `wnacg` |
| `769844263` | 59 | `jm` |
| `236897507` | 31 | `hcomic` |
| `258019538` | 26 | `hitomi` |
| `740690276` | 11 | `jcomic` |
| `385625716` | 10 | `ehentai` |
| `557997769` | 6 | `copy_manga` |
| `637999886` | 5 | `Komiic` |
| `29663848` | 4 | `hot_manga` |
| `981441865` | 2 | `ManHuaGui` |
| `42816288` | 2 | `manwaba` |

**注意：venera 用 Dart 的 `String.hashCode`，不是 Java 的。** 用 Java 算法复刻会全部对不上（`nhentai` 的 Java hash 是 `1915256025`，Dart 是 `264196719`）。见 venera `lib/foundation/comic_type.dart:32-38`。

两个真问题：

1. **源卸载后无法反查 key**：`type` 是 `key.hashCode`、**不可逆**；`_jsSourceKeyFromInstalledSources`（`comic_source_type_registry.dart:412-421`）只遍历 `JsSources.installedSourceNames`，源一卸载就永久查不出是哪个源 → 显示名退化成 `'$type'`（L294-295），打开逻辑也找不到降级目标。
2. **导入时匹配不到源就整行丢弃**：`venera_import_service.dart:641-644` 与 L716 附近，`mapping.type == null` 时 `continue`，**用户收藏数据永久丢失**。

用户原话：

> 「不管有没有源导入我们都应该有对应的源显示才对……并且没有对应的js源安装也只是打不开而已还能显示才对」

### 13.2 方案

**A. 新建 `lib/foundation/source_type_index.dart`**：持久化「`type` hash → `{ sourceKey, displayName, isBuiltIn }`」反向索引。
- 存储：**独立 JSON 文件**（不是 settings 槽位 —— 这是数据不是配置；settings 有 231 槽位上限与严格登记制度，动态映射表塞进去不合适）。用户已确认选此方案。
- 写入：venera 包导入时（那时能从包内 `.js` 拿到 key 与 `name`，**与是否安装无关**）。
- 读取：`ComicSourceTypeRegistry` 的最后一级兜底（`sourceKeyOf` / `displayNameOf` 已在装源反查之后）。
- 容错：JSON 损坏 → 当空表 + 记日志，不中断启动。
- 卸载源时**不删记录**（历史收藏仍要显示名）；仅用户清除数据时整体清空。

**B. 导入时写入索引**：`user_data_transfer_venera.dart` 把 `sourceKeys`（现为 `List<String>`）扩展为可携带 `name`；新增 `extractVeneraJsSourceName`（与既有 `extractVeneraJsSourceKey` 并列，正则 `static (const)? String name = "..."`）。提不到 name 时退化为 `sourceKey`。

**C. 匹配不到源时不丢数据**：`mapVeneraFavoriteType` 改为返回「保留原始 venera type」的映射（`isUnknownSource: true`），`_importFavorites` / `_importHistories` **不再 `continue`**，仍记 warning 但照常落库。
- ⚠️ 这引入一种**新的合法落库形态**（原始 venera 大数）。`storageTypeOf` 现有逻辑 `sourceKeyOf(type)?.hashCode ?? type` 会把它改写成裸 key hash —— 需确认对 `isUnknownSource` 是否安全，必要时跳过改写。

**D. 显示兜底**：索引也没有记录时，把 `'$type'` 换成友好文案（如 `未知来源(#823512256)`，保留数字便于排查）。

### 13.3 验收

1. 导入后收藏条目显示源名（不是数字）：「精灵」夹 115 行分别显示 `nhentai` / `紳士漫畫` / `hcomic` / `禁漫`。
2. **卸载对应 JS 源后重启**，收藏仍显示源名（靠索引，不靠安装状态）。
3. 包内缺某源 `.js` 时，该 type 的行**仍然落库**（数量对得上），只是显示「未知来源」。
4. JSON 索引文件损坏 → 应用正常启动，退化为原行为。
5. 重复导入幂等，索引不重复膨胀。
6. `dart analyze lib` 0 问题；定向测试全绿。
7. 真机验证：导入用户那个 `1796496419.venera`，收藏夹页面无裸数字。

### 13.4 已知风险

- `storageTypeOf` 改写新形态 type 可能破坏去重 / 下载 id 候选 / 封面属主三条链路 → 必须逐条核对后再决定是否跳过改写。
- 索引文件与 JS 源安装状态之间可能不一致（用户手动删源文件）→ 以索引记录为显示依据，不影响功能。
- 旧数据（本改动前已导入的）不会被自动修复；用户明确「我们这个还没更新发布」，**不要求兼容旧数据**，重新导入即可。

## 14. 实施记录：type → 源标识持久化索引与导入不丢数据（2026-12-11）

**问题**：① `type` 是 `key.hashCode`、不可逆，反查只遍历已装源，卸载即永久失效；② 导入时映射失败整行 `continue`，用户收藏/历史永久丢失。
**方案**：新增 `SourceTypeIndex`（独立 JSON），导入时登记全部已知落库形态；映射失败保留原始 venera type 并照常落库；注册表加第四级兜底。
**验收**：`dart analyze lib` 0 问题；`source_type_index_test` 13 例、`comic_source_type_registry_index_test` 9 例、`venera_type_mapping_test` 27 例、`user_data_transfer_venera_test` 12 例、`venera_import_service_test` 22 例全过；真机未验（本会话禁 build/run）。

### 14.1 与 §13.2 方案的差异（都有实测依据）

- **名字正则按真实源码写法**：venera 源是类字段 `name = "紳士漫畫"`（`assets/js_source/init.js` 基类即如此），不是 `static String name`。`extractVeneraJsSourceName` 用与 `key` 相同形状的 `\bname["']?\s*[:=]\s*["']([^"']+)["']`，单条正则同时覆盖类字段 / `static` / 对象字面量；`.data` 只有文件名时名字留空，由调用方退化成 key。
- **`sourceKeys` 保持 `List<String>`，并列新增 `sourceKeyNames: Map<String,String>`**：映射层入参是 key 列表、显示名只在索引写入时用；并列结构让两侧职责不混，且不改 `mapVenera*Type` 的签名（调用点零改动）。
- **索引要登记「落库形态」而不只是 `mapping.type`**：用户实测的 `823512256` 正是 `'wnacg'.hashCode` —— `_insertComic` 的 `storageTypeOf` 在**源已装**时会把 `custom_<key>` 哈希归一成裸 key 哈希，只登记 `mapping.type` 达不到「导入后收藏显示源名」。现在每个源登记：映射形态、裸 key 哈希、`custom_js_<key>` 哈希、收藏落库归一形态；撞内置枚举（0~9）的一律跳过。
- **`storageTypeOf` 不查索引**（§13.4 风险项的处理）：用前两级（历史别名 → 已装源）归一，索引只作反查/展示依据。这样落库形态与改动前逐字节一致，新形态（原始 venera 大数）原样保留，不搅动去重 / 下载 id 候选 / 封面属主。
- 索引显示名兜底：安装状态优先（已装源名）→ 索引 `displayName`（卸载后仍显示真名）→ 裸 key → `未知来源(#<type>)`。缓存靠 `SourceTypeIndex.revision` 比对清零，索引加载/写入后不会残留数字名。

### 14.2 发现但未改（属另一处既有缺陷，改动会外溢）

`comic_source_type_registry.dart` 的 `_jsSourceKeyFromInstalledSources` / `_addJsSourceTypeVariants` 第二个候选串拼成了 `'custom_' + 'custom_js_' + key`（即 `custom_custom_js_wnacg`），注释意图是 `custom_js_<key>` —— 导致**已装源**也认不出 `custom_js_<key>.hashCode` 形态。修它会连带改变 `storageTypeOf` 对 JS 页面写入收藏的落库形态（`custom_js_` → 裸 key 哈希），而裸 key 哈希目前在 `local_favorites.dart` 的 `_sourceDeclaresType` 里又不被接受，风险超出本次边界。本次改为让导入索引登记 `custom_js_<key>` 形态，**从 venera 导入过源的用户**的 JS 页面收藏/历史也能显示源名；手工装源的用户仍受该缺陷影响，建议另开主题修（修时同时补 `_sourceDeclaresType` 的裸 key 形态）。

### 14.3 未做

- `SourceTypeIndex.clear()` 只提供 API，未接到「清除数据」入口（`lib/pages/settings/**` 属本次禁改边界）。
- 旧数据（本改动前导入的）不自动修复，重新导入即可（§13.4 已定）。
- 真机导入 `1796496419.venera` 复验（§13.3 第 7 条）仍未做。

## 15. nhentai 导入封面 URL 归一：双后缀 + 协议相对（2026-12-15）

**性质：修复**（同主题追加章节，不新开编号）。对应待办：[交接待办](../../../交接待办.md) 第 142 条（2026-12-15 真机验证通过后已移出；见 §15.5）。

### 15.1 问题

用户 2026-12-14 真机反馈：「一开始 R18 关的，JS 源能打开，但封面还是不行」「登录后还是这样并且封面也还是那样」；收藏页 nhentai 条目封面大面积显示占位、少数能显示。

用 12-06 导出的真实包（`build\venera_pack_probe`，只读）统计 nhentai（`type=264196719`）封面：

| 形态 | 收藏（共 1402） | 历史（共 883） | 结果 |
|---|---|---|---|
| `cover.webp.webp` | 735 | 435 | 必然 404 → 占位 |
| `cover.jpg.webp` | 38 | 28 | 必然 404 → 占位 |
| 协议相对 `//t*.nhentai.net/...` | 781（含上两类 510） | 50（含上两类 23） | 被当本地路径 → 占位 |
| 绝对地址且单扩展名（`cover.jpg` / `cover.webp` / `cover.png`） | 358 | 240 | 正常显示 |
| 裸文件名（如 `cover.webp`，无 host） | 0 | 154 | 不是可请求 URL，不在本次范围 |

- **双后缀必然 404**：nhentai 真实封面只有 `cover.webp` / `cover.jpg` / `cover.png`（上表 358 + 240 条单扩展名即此形态）。被追加的后缀**恒为 `webp`**：原来 `cover.webp` → `.webp.webp`，原来 `cover.jpg` → `.jpg.webp`。所以 `.jpg.webp` 的还原目标是 `cover.jpg` 而**不是** `cover.webp`（被追加的是常量 webp，前半段才是站点原值）。
- **协议相对同样是坏的**（原以为正常，实测证伪）：`work_cover_resolver._isOnlineCover` 要求 `scheme` ∈ {http, https}；`//t1.nhentai.net/...` 会被当作**本地文件路径**去 `File.exists()`，失败后回落 → 占位。全仓只有内置 nhentai 解析（`nhentai_main_network.dart`）与 `normalizeEhCoverUrl` 两处补 `https:`，都不经过 venera 导入的收藏/历史。**只去双后缀的话，收藏仍有 781/1402 条占位。**

### 15.2 方案

新增 `lib/foundation/cover_url_normalizer.dart`（本次唯一新文件），两个纯函数：

1. `stripDuplicateImageExtension(value)`：只对字符串末尾做减法；仅当「最后一个扩展名是 `webp`」或「两个扩展名相同」时删掉最后一个；`.png.jpg` / `.webp.jpg` / `.jpg.png` 保守不动（合法转码命名）；不动 host / query / 协议相对前缀，也不补 scheme。
2. `normalizeNhentaiCoverUrl(url)`：**仅 `nhentai.net` 及其子域**生效；① `//` 开头补 `https:`（用 `Uri.replace(path:)` 只换 path，保留 query / port / userInfo）；② 调 1。非 nhentai 域原样返回（只 trim），连 `//` 也不补 scheme；带 query 的双后缀不猜（实测包内无此形态）。

**为什么只在 nhentai 域**：全包 2372 收藏 + 1796 历史扫过一遍，双后缀只出现在 nhentai、host 全是 `t{1,2,3,4,9}.nhentai.net`（另有 `i3` 单扩展名 1 条）；其它源（wnacg / h-comic / jm / jcomic R2 等）0 条。`.jpg.webp` 在真实 CDN 上是合法的转码命名，通用去重会误伤。

**调用点只放三处（两入口层）**，不散到页面：

| 位置 | 作用 | 改动 |
|---|---|---|
| `user_data_transfer_venera.dart` 解包层 | 新导入落库即干净 | `_readFolders` 的 `cover_path`、`_readHistories` 的 `cover` 各调用一次 |
| `local_favorites.dart` `FavoriteItem` | 旧数据读取兜底 + 全入口收口 | 主构造（`fromDownloadedItem` 经此）、`fromRow`、`fromJson` |
| `history.dart` `History` | 旧数据读取兜底 + 旧 JSON 路径 | `fromRow`、`fromMap` |

- **不改库**：旧行仍是旧值，读出时归一；重新导入后落库即新值。旧数据**无需重导**即可显示——与 §13.4「旧数据不自动修复」不同，因为这是纯展示映射，不需要数据迁移。
- **不放在 `resolveWorkCover` / 收藏页**：`resolveWorkCover` 是收藏 / 历史 / 在线详情 / 搜索共用入口，改它会把规则套到实时源 URL 上（在线详情封面由站点当下给出，没有 venera 追加后缀的问题）。模型入口收口后，收藏页 `fallbackCover`、`WorkCoverBuilder.identity`、本地搜索 `LocalSearchCoverResolver`、服务端接口、AI 工具、转出备份都自动拿到干净值，无需逐页打补丁。
- **`CoverIdentity` 不受影响**：`CoverIdentity.key` = `['source', sourceKey, installationId, workId]`，**不含 coverPath**；封面缓存 / 保留 / 属主 key 全由 `identity.key` 派生。`local_favorites.dart:1365` 的 `(type.key, target, coverPath)` 只是 `WorkCoverBuilder.identity`（重查触发键），归一后新旧值一致，不会造成缓存 key 失配。
- **转出侧顺带修正**：收藏转出 `favorite_export_adapter._localPathOrEmpty` 之前会把 `//t1.nhentai.net/...` 当「含 `/` 的本地路径」写进「封面路径」列；归一成 `https://` 后按 URL 正确置空（`favorite_export_adapter_test` 增一条断言）。
- **图片收藏不涉及**：venera `image_favorites` 导入时 `cover` 恒为空串，`other` JSON 只带 `imageKey`，没有封面 URL。
- **`4t.webp.webp`**（用户日志 23:22:58）：全包全表全列扫描 **0 条**含 `4t`；App 内也无任何追加扩展名的拼装（`parseNhentaiPreviews` 与 venera `nhentai.js` 都原样取 `data-src`）。判定为设备上另一份未纳入探针的数据或站点/上游自带；规则对 `4t.webp.webp → 4t.webp` 同样生效，已写进测试与 V15 导入用例。

### 15.3 验收与实测

- 新增 `test/nhentai_cover_url_normalization_test.dart`：**32 例**全过（纯函数矩阵、协议相对、带 query、非 nhentai 域、大小写 host、旧行 `FavoriteItem.fromRow` / `History.fromRow` / 主构造 / `fromJson` / `fromMap` 兜底）。
- `test/venera_import_service_test.dart` 增 **V15**（nhentai 收藏 5 行 + 历史 2 行：`cover.webp.webp` / `cover.jpg.webp` / `//t1...` / 正常 / 其它源 / `4t.webp.webp`）：断言**落库 cover 即归一**、`FavoriteItem.fromRow` 与 `History.fromRow` 读出归一；该文件 **23 例**全过。
- `dart analyze lib`：**0 问题**。
- 回归：解码层 `user_data_transfer_venera_test` + `venera_type_mapping_test` **39 例**全过；收藏 / 历史 / 封面 12 文件 **138 例**全过。`test/local_search_cover_recovery_test.dart` 仍有 13 个**基线既有失败**（[32 号计划](32-计划-本地搜索标签翻译与中繁反查.md) 已记 `+6 -13`，与本次无关；该文件所有封面输入均为本地路径 / `http://127.0.0.1` / 带 query URL，归一函数对其恒等）。
- 真机验证（2026-12-15）：用户 13:07 确认「封面确实正常显示了」（旧数据未重导），此前成片占位的 nhentai 条目封面已恢复；详见 §15.5。自动化基线如上。

### 15.4 未做 / 边界

- 历史里 1 条**裸文件名** `cover.webp.webp`（无 host）不归一：没有 host 的串不是可请求 URL，改成 `cover.webp` 同样取不到图，故保持原样（其余 153 条裸 `cover.webp` / `cover.jpg` 也不动）。
- 带 query 的双后缀（如 `.../cover.webp.webp?x=1`）不猜、保持原样；实测包内无此形态。
- 未改 `lib/network/nhentai_network/**`（另一子代理在改）与 `lib/pages/favorites/local_favorites.dart`（模型层收口后页面无需改）。
- 架构页未新增 venera 导入专页（`docs/架构/` 尚无该模块页）；本次的不变量集中在本文 §15 与本文件头注释，待该模块有专页时再迁入。

### 15.5 真机验证（2026-12-15）

- 用户 2026-12-15 13:07 确认「封面确实正常显示了」：此前成片占位的 nhentai 条目封面已正常显示；本次为旧数据直接查看（未重新导入），读取兜底（`FavoriteItem` / `History` 读出归一）在真机生效，对应待办 142 的主项闭环（142 已移出）。
- 对应原待办 142 的验证项：**①（收藏夹 nhentai 封面恢复）与 ③（老数据不重导即恢复）已由用户确认**；② 历史页 nhentai 条目、④ 重导后库内单扩展名、⑤ 本地搜索封面、⑥ 其它源封面不受影响、⑦ 日志不再请求 `cover.webp.webp` / 站点封面文件排查**未逐一真机核对，保持未验**（自动化基线见 §15.3，不宣称真机通过）。
