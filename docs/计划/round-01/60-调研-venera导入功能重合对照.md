# 60 · 调研 · venera 导入功能重合对照

> 涵盖：venera（`D:\Flutter_Projucts\github\venera`，v1.6.3）与 PicaKeep（本仓 v1.13.0+21）**逐生态**的数据层对应关系，用于判断在「导入导出」处新增「导入 venera」时，哪些模块要做转换、哪些直接跳过。
> 状态：**持续中**（本文件只做对照与判定，未动任何代码；用户决策已记入 §10，下一步转实施计划）
> 详细取证（逐字 SQL、真实库实测、失败实验）见项目外调研：`D:\Flutter_Projucts\Doc_skill\Doc\Venera与PicaKeep本地数据生态与数据库复用调研.md`。
> 核实方式：本仓代码逐行核对 ＋ venera 源码逐字比对 ＋ 本机真实库（`%APPDATA%\com.github.pacalini\pica_comic`、`%APPDATA%\lingxue\picakeep`）实测。

---

## 1. 一句话结论

**两边同血统（都是 PicaComic 分支），功能面几乎一一对应，但数据层已分叉；真正要写转换代码的只有 6 个生态，其余都是「跳过」或「本机保留」。已下载经用户拍板改走「目录扫描重建」，不依赖导出包。**

| 分类 | 生态数 | 生态 |
|---|---|---|
| **A 可搬，需写转换** | 6 | 作品收藏、收藏夹、阅读历史、图片收藏、Cookie、账号 |
| **B 有对应但不宜搬** | 5 | 设置、缓存、封面、搜索历史、下载任务队列 |
| **C 无对应（直接跳过）** | 12+ | 收藏分组、回收站、本地库扫描、待翻译标签、查询收藏、Pixiv 图集、服务端、操作队列、JS 源、章节分组…… |
| **D 不在导出包里，改走扫描** | 1 | 已下载（`local.db` 不在包内）→ **扫描 venera 下载目录重建 `download.db`**，见 §11 |

> **最需要先决的事**：venera 的 `.venera` 导出包里**没有 `local.db`**（`venera/lib/utils/data.dart:32-35` 只打 `history.db` / `local_favorite.db` / `appdata.json` / `cookie.db` / `comic_source/*`）。用户已确认 venera 与原项目一样「文件直接丢下载目录」，故「已下载」改为**扫描目录重建记录**，不解析 `local.db`。通道②（桌面直读数据目录）经用户决定**不做**。

---

## 2. 两条导入通道（决定了哪些生态可及）

| 通道 | venera 侧能拿到什么 | 可行性 | 对应实现 |
|---|---|---|---|
| **① `.venera` 导出包** | `history.db`、`local_favorite.db`、`appdata.json`、`cookie.db`、`comic_source/*` | ✅ 用户主动导出，跨平台可用 | 新增 `UserDataTransfer.importVenera(path)`，与现有 `.picadata` 并列 |
| **② venera 数据目录直读** | 上列全部 ＋ **`local.db`**、`local_path`、`downloading_tasks.json`、`favorite_cover/` | ⚠️ 仅**桌面端**可行（Windows `%APPDATA%\com.github.wgh136.venera`、Linux `~/.local/share/...`）；Android 因包名隔离（`com.github.wgh136.venera` vs `lingxue.picakeep`）**不可达** | 仿现有 `getOriginalManagedDataRoot()`（`foundation/local_data_source.dart:42-62`）加 `getVeneraDataRoot()` |

**取舍建议**：先做通道①（覆盖面已够 6 个 A 组生态），通道②作为桌面增强再议。

---

## 3. 功能重合总表（核心）

> 「重合」列：✅ 同构可直接转 ｜ ⚠️ 同义异形需转换 ｜ 🔀 部分重合需裁剪/降级 ｜ ❌ 无对应
> 「包」列：该数据是否在 `.venera` 导出包里。

| # | 功能 | venera 侧真源 | PicaKeep 侧真源 | 重合 | 包 | 导入动作 |
|---|---|---|---|---|---|---|
| 1 | **作品收藏** | `local_favorite.db` / 动态表 `(id,name,author,type,tags,cover_path,time,display_order,translated_tags)` PK`(id,type)` | `local_favorite.db` / 动态表 `(target,name,author,type,tags,cover_path,time,display_order)` PK`(target,type)` | ⚠️ | ✅ | `id→target`；`type` 反查；丢 `translated_tags` |
| 2 | **收藏夹** | 表即夹，清单 = `sqlite_master` 减 2 表 | 表即夹 + **组库** `local_favorite_groups.db` | 🔀 | ✅ | 建夹 → 全部落**默认组**（venera 无分组概念） |
| 3 | 收藏夹排序 | `folder_order(folder_name, order_value)` | 逐字相同 | ✅ | ✅ | 直接搬 |
| 4 | 收藏夹网络同步 | `folder_sync(folder_name, source_key, source_folder)` | `folder_sync(folder_name, time, key, sync_data)`（**遗留表**，无写入） | ❌ | ✅ | **不搬**（语义不同且本仓已废弃） |
| 5 | **阅读历史** | `history.db` / `history` `(id,title,subtitle,cover,time,type,ep,page,readEpisode,max_page,chapter_group)` PK`id` | 同库同表 `(target,...,readEpisode,max_page)` PK`target` | ⚠️ | ✅ | `id→target`；**`ep/page` 1-based 减 1**；`readEpisode` 拆解 |
| 6 | 章节分组 | `history.chapter_group`（1-based） | **无此列** | ❌ | ✅ | 丢弃（或加列，不建议） |
| 7 | 已读章节集合 | `readEpisode`：逗号串，元素可 `"组-章"` | 逗号串，**纯数字** | ⚠️ | ✅ | 拆分：取章号；组号无处存 → 丢 |
| 8 | **图片收藏** | `history.db` / `image_favorites` **一作品一行** `(id,title,sub_title,author,tags,translated_tags,time,max_page,source_key,image_favorites_ep JSON,other)` PK`(id,source_key)` | `history.db` / `image_favorites` **一图一行** `(id,title,cover,ep,page,other)` PK`(id,ep,page)` | ❌ | ✅ | **表名相同、结构完全不同**：JSON 展开成行；`cover` 列需回填 |
| 9 | **Cookie** | `cookie.db` / `cookies`（**一份共用**） | `cookies.db` ＋ `eh_cookies.db`/`jm_cookies.db`/`komiic/cookies.db`/`pixiv_cookies.db`（**一源一库**） | ⚠️ | ✅ | 表结构逐字相同 → **一库分发多库**（已有先例） |
| 10 | **账号** | `comic_source/<key>.data` | 同路径同格式 | ⚠️ | ✅ | 沿用现有 `_adaptSourceData`（JM `id→uid`、nhentai 补 token） |
| 11 | **已下载记录** | `local.db` / `comics` `(id,title,subtitle,tags,chapters,cover,comic_type,downloadedChapters,created_at)` PK`(id,comic_type)` | `<下载根>/download.db` / `download` `(id,title,subtitle,time,directory,size,json)` PK`id` | ⚠️ | ❌ | **仅通道②**；字段需重建 `json` 列 |
| 12 | 已下载文件（磁盘） | `<local>/作品目录/cover.<ext>/章节目录/页图` | `<下载根>/作品目录/cover.jpg/章节目录/页图` | ✅ | — | 结构同构；可不搬文件，只搬记录或只重扫描 |
| 13 | 本地漫画 | `local.db` 同表 `comic_type=0` | 独立体系：本地库扫描 + `local_trash.db` | 🔀 | ❌ | 只能落成「图集」条目；不建议 |
| 14 | 设置 | `appdata.json` **对象** `{settings:{键:值}}` | `<dataPath>/settings` **数组 231 槽**（位置寻址） | ❌ | ✅ | **不导入**（现有 `_importSettings` 对对象格式已明确跳过，`user_data_transfer.dart:941-953`） |
| 15 | 阅读器设置 | `appdata.settings` 字符串键 | 设置槽 + `comicSpecificSettings` | ❌ | ✅ | 不导入 |
| 16 | 搜索历史 | `appdata.json` 顶层 `searchHistory` | prefs `search` | 🔀 | ✅ | 可选：现有代码不读，需新增 |
| 17 | 缓存 | `cache.db` / `cache` | 无统一索引库 | ❌ | ❌ | 不搬（本就应重建） |
| 18 | 封面缓存 | `favorite_cover/` | `favoritesCover/` + `cover_lifecycle/ledger.db` | ❌ | ❌ | 只搬 `cover_path` 字符串，各自重建 |
| 19 | 下载任务队列 | `downloading_tasks.json` | `download_queue.json` | ❌ | ❌ | 不搬（在途任务不应跨端恢复） |
| 20 | **收藏分组** | **无** | `local_favorite_groups.db` | ❌ | — | venera 数据一律归默认组 |
| 21 | 回收站 | **无** | `local_trash.db` | ❌ | — | 无输入 |
| 22 | 待翻译标签 | **无** | `untranslated_tags.json` | ❌ | — | 无输入（可由收藏标签重算） |
| 23 | 查询收藏/屏蔽词 | **无** | `QueryCollections`（prefs `favoriteTags`/`blockingKeyword`） | ❌ | — | 无输入 |
| 24 | Pixiv 图集 | **无**（无内置 Pixiv 源） | `pixiv_library`/`pixiv_folders`/`pixiv_operations`/`pixiv_folder_identity` | ❌ | — | 无输入 |
| 25 | JS 源 | ✅ 核心（`assets/init.js`） | ❌（改用声明式源） | ❌ | ✅ | 源脚本不搬；同名 key 的源需用户自行启用 |
| 26 | 声明式源 | ❌ | ✅ `comic_source/declarative/` | ❌ | — | 无输入 |
| 27 | 关注更新 | ✅ `follow_updates` | ❌ | ❌ | ✅ | 丢弃（`has_new_update` 等列） |
| 28 | 历史刷新 | ✅ `refreshAllHistoriesStream` | ❌ | ❌ | — | 无对应 |
| 29 | WebDAV 同步配置 | ✅ `appdata.settings.webdav` | ✅ 设置槽 45/46 | 🔀 | ✅ | 不导入（配置含凭据且路径/URL 属设备） |
| 30 | AI / 服务端 / 操作队列 | venera 有 AI、无服务端 | 有 AI、服务端、操作队列通知 | — | — | 与导入无关 |

---

## 4. A 组详表：可搬，需写转换（真正的工作量）

### 4.1 作品收藏 ＋ 收藏夹（最值得先做）

| 项 | venera | PicaKeep | 转换规则 |
|---|---|---|---|
| 主键列 | `id` | `target` | 列名映射 |
| 主键 | `(id, type)` | `(target, type)` | 同上 |
| `type` | **`sourceKey.hashCode`**（新数据）或老映射 `0..6` | 内置枚举 `0..9` ＋ 自定义源 `sourceKey.hashCode` | 见 §5 映射表 |
| `translated_tags` | 有 | **无** | 丢弃（可由标签表重算） |
| `tags` | 逗号串 | 逗号串 | 直接搬 |
| `time` | `YYYY-MM-DD HH:MM:SS` | 同格式（`getCurTime()`） | 直接搬 |
| `display_order` | 有 | 有 | 直接搬 |
| 收藏夹 | 表即夹 | 表即夹 | 逐表建夹 |
| 分组 | 无 | 有 | 全部归 `localFavoriteDefaultGroupId` |

### 4.2 阅读历史

> **2026-12-05 重大更正**：本节原写「本仓 0-based、需 `pk = venera - 1`」，**经复核为错误**，已按代码改正。详见 §20。

| 项 | venera | PicaKeep | 转换规则 |
|---|---|---|---|
| 主键列 | `id` | `target` | 列名映射 |
| `ep` | **1-based**，0 = 未读哨兵 | **1-based**，0 = 从头/未读哨兵 | **同值直接搬，不做 ±1**；0 保持 0 |
| `page` | **1-based**，0 = 未读哨兵 | **1-based**，0 = 从头/未读哨兵 | 同上 |
| `readEpisode` | 逗号串，可含 `"组-章"` | 纯数字集合 | `"组-章"` → 取章号；组信息丢弃 |
| `chapter_group` | 有 | 无 | 丢弃 |
| `max_page` | 有 | 有 | 直接搬 |
| `type` | 同 §5 | | |
| 特殊 target | 无 | — | venera 无 `local_download::` 前缀，不会产生该形态 |

> ⚠️ **这里曾经是最容易搞错的地方**：两边列名都叫 `ep`/`page`、类型都是 `int`，但**不是**「一个 1-based 一个 0-based」。
> 复核证据：`lib/pages/reader/reading_logic.dart:572-573` 注释「当前的章节位置, 从1开始」；`lib/pages/reader/comic_reading_page.dart:295-311` 首页写 `ep=0/page=0`、否则 `h.ep = logic.order`、`h.page = logic.index`；`lib/foundation/history_open_mode.dart:83-88` 把 `item.page == 0` 收敛成 1。
> **口径**：0 只表示「从头/未读」，1 起才是真实位置；所以 venera 的值原样搬即可。

### 4.3 图片收藏（结构差异最大，工作量也最大）

| 项 | venera | PicaKeep |
|---|---|---|
| 粒度 | **一作品一行**，页级信息塞 JSON | **一图一行** |
| 主键 | `(id, source_key)` | `(id, ep, page)` |
| 来源 | `source_key` 独立列 | 无独立列（老数据靠 `id` 的 `-` 前缀） |
| 章节 | JSON 内 `ep`（**1-based**，0→1） | `ep` 列（**1-based**） |
| 页码 | JSON 内 `page`（**1-based**） | `page` 列（**1-based**） |
| 图片线索 | `imageKey`（源侧标识） | **`cover` 列存图片文件路径**（`NOT NULL`） |

> 更正（2026-12-05）：原写 `ep` 0-based、`page` 写入时 `+1`，**错误**。本仓 `page` 已是 1-based（`image_view.dart:104` 的 `page: imageIndex + 1` 就是从 0 基下标转 1 基页码），**同值直接搬**。

venera 的 JSON 结构（`image_favorites_ep` 列）：

```json
[{"eid":"<章节id>","ep":1,"maxPage":40,"epName":"第1话",
  "imageFavorites":[{"page":3,"imageKey":"…"},{"page":7,"imageKey":"…","isAutoFavorite":true}]}]
```

**转换必须双向展开**：外层每个作品的每个 ep 的每张图 → 一行；`ep`/`page` 同值搬；`cover` 列填什么见 §12（已验证可直接用空串，有先例 `remote_library_data_source.dart:533`）。

> 现有通用合并助手 `mergeSqliteDatabases` 对此表会**直接抛错**：venera 无 `cover` 列，而本仓该列 `NOT NULL`。实测见项目外调研 §七 E3。**所以这张表不能走通用合并，必须专用转换器。**

### 4.4 Cookie ＋ 账号

| 项 | venera | PicaKeep | 转换规则 |
|---|---|---|---|
| Cookie 表结构 | `(name,value,domain,path,expires,secure,httpOnly)` PK`(name,domain,path)` | **逐字相同** | 表结构无需转换 |
| Cookie 库布局 | **1 份** `cookie.db` | **多份**（共用 + 各源） | 一份字节分发到多库（现有 `_importCookies` 已实现同款逻辑，`user_data_transfer.dart:1452-1475`） |
| 账号文件 | `comic_source/<key>.data` | 同 | 沿用 `_adaptSourceData`（`:1526-1553`） |

> ⚠️ 风控：跨应用搬 Cookie 属账号凭据迁移，需在 UI 明确告知；`filePath` 里的源 key 大小写要归一（venera 全小写 `komiic`，本仓历史数据出现过 `Komiic`）。

---

## 5. `type` 映射表（收藏/历史共用，必须逐条写死）

PicaKeep 的枚举（`foundation/local_favorites.dart:199-212`、`foundation/history.dart:119-132`）：

| 源 | PicaKeep 收藏 type | PicaKeep 历史 type | venera 老映射 | venera 新数据（`sourceKey.hashCode`，Dart 3.11.4 实测） |
|---|---|---|---|---|
| PicACG | `0` | `0` | `0` | `'picacg'` = 553570794 |
| E-Hentai | `1` | `1` | `1` | `'ehentai'` = 385625716 |
| 禁漫 | `2` | `2` | `2` | `'jm'` = 769844263 |
| Hitomi | `3` | `3` | `3` | `'hitomi'` = 258019538 |
| 绅士漫画 | `4`（htManga） | `4`（htmanga） | `4`（源 key 归一 `wnacg`） | `'wnacg'` = 823512256 |
| NHentai | **`6`** | **`5`** | 收藏 `6` / 历史 `5` | `'nhentai'` = 264196719 |
| 拷贝漫画 | `7` | — | 无 | `'copy_manga'` = 557997769 |
| Komiic | `8` | — | 无 | `'Komiic'` = 637999886 |
| Pixiv | `9` | `8` | venera 无 | — |

**自定义源是天然对齐的**（两边都用 Dart `String.hashCode`），所以**转换算法**建议：

```text
venera 的 type 值 t →
  1. 若 t ∈ {0,1,2,3,4,5,6}：按「venera 老映射 → PicaKeep」查表（注意历史表 5=nhentai）
  2. 否则：尝试把 t 当「已有源 key 的 hashCode」反查（本仓内置 key 逐个比对）
  3. 仍查不到：原值保留（自定义源；两边 hashCode 天然一致）
```

> ⚠️ **`nhentai` 在收藏表是 6、在历史表是 5** —— 两边都继承了这个历史包袱。**收藏与历史必须用两张独立映射表**，不能共用（venera 自己的导入代码就是分开写两张 switch）。

---

## 6. B 组：有对应但不宜搬（明确写「跳过」并告知用户）

| 生态 | 为什么不搬 |
|---|---|
| 设置（含阅读器） | venera 是 `{键:值}` 对象，本仓是 231 槽**位置寻址**数组，语义无逐项对齐；现有代码对对象格式已明确「只提示、不覆盖」（`user_data_transfer.dart:941-953`） |
| 缓存 | 设备/网络相关，本就应重建 |
| 封面缓存 | 路径与生命周期体系不同（本仓有 `cover_lifecycle/ledger.db`）；只搬 `cover_path` 字符串即可 |
| 搜索历史 | 可搬但价值低且需新增解析；venera 的 `searchHistory` 在 `appdata.json` 顶层 |
| 下载任务队列 | 在途任务不应跨端恢复（目录、进度、句柄都无法对应） |
| 收藏夹网络同步 | 两仓 `folder_sync` 语义不同，且本仓该表已废弃（无写入） |

---

## 7. C 组：venera 有、本仓无（丢弃即可）

| venera 独有 | 说明 |
|---|---|
| JS 源脚本 | 本仓用声明式源，不搬；venera 的 `comic_source/*.js` 直接忽略 |
| Headless 命令行 | 无对应入口 |
| 章节分组 `chapter_group` | 本仓历史无此列，丢弃 |
| 关注更新 `follow_updates` | 本仓无此功能，丢弃 `has_new_update` 等 |
| 历史信息刷新 | 本仓无此流程 |

**本仓有、venera 无**（导入时无输入，无需处理）：收藏分组、回收站、待翻译标签、查询收藏/屏蔽词、Pixiv 图集、服务端/Web 控制台、操作队列通知、本地库扫描、封面生命周期。

---

## 8. 已下载专项（用户特别点名，需单独决策）

「已下载-已下载」是**功能重合但通道不通**的典型：

| 维度 | venera | PicaKeep |
|---|---|---|
| 记录库 | `local.db` / `comics` | `<下载根>/download.db` / `download` |
| 一行 = | 一个作品（含章节 JSON） | 一个作品（含 `json` 模型序列化） |
| 目录列 | `directory`（相对 `local_path` 或绝对） | `directory`（相对下载根的单段名） |
| 章节 | `chapters` JSON ＋ `downloadedChapters` JSON | `json` 内各源模型字段（`downloadedEps`/`chapters`） |
| 磁盘结构 | 作品 / `cover.<ext>` / 章节目录 / 页图 | 作品 / `cover.jpg` / 章节目录（数字序号）/ 页图 |
| 是否在导出包 | ❌ **不在** | — |

**三条可选路径**：

| 路径 | 做法 | 代价 | 建议 |
|---|---|---|---|
| **D1 通道② 直读** | 桌面端读 venera 的 `local.db`，转成 `download` 表 | 需新建 40+ 字段的模型反序列化；章节结构重建 | 工作量最大，但唯一「无损」 |
| **D2 重扫描** | 把 venera 下载目录设为本仓「本地漫画路径」，靠既有扫描 | 元数据（作者/标签/来源/作品 id）全丢；多章作品裂成多个图集 | ✅ **零开发**，先推荐给用户 |
| **D3 文件导出** | venera 下载目录 → 打包成 CBZ → 本仓导入 | 体积膨胀、需全量导出 | 备选 |

> 结论（**已被 §10 用户决策取代**）：用户决定「做」，且认定 venera 文件同样直接落在下载目录，故采用 **D2+（扫描重建 `download.db`）**，而非 D1 解析 `local.db`。见 §11。

---

## 9. 落地建议（供下一步计划使用）

**分期（按 2026-12-05 用户决策修订）**：

| 期 | 内容 | 估算 |
|---|---|---|
| P1 | 通道① ＋ 收藏夹/作品收藏（含 `type` 映射） | 2~3 人日 |
| P2 | 历史（含 `ep/page` 基准换算、`readEpisode` 拆解） | 1~2 人日 |
| P3 | 已下载（扫描目录 → 生成 `download.db` 记录，见 §11） | 2~3 人日 |
| P4 | 图片收藏（JSON 展开 ＋ 扫描回填 `cover`，见 §12） | 2~3 人日 |
| P5 | Cookie 分发 ＋ 账号适配（复用现有实现） | 0.5~1 人日 |

> 顺序说明：**P3 必须在 P4 之前**——图片收藏要靠「作品 id → 目录」的桥接才能定位文件，而桥接来自 P3 生成的 `download.db`（§12）。
> 通道②（桌面直读）经用户决定**不做**，不占期。

**复用现有框架**（重要，避免重写）：

- 导入窗口锁：`runWithOwnedSqliteInputLock`（`user_data_transfer.dart:565-567`）
- 收藏夹 → 默认组：可直接走现有无分组包路径（`_importDatabase` 后由 `LocalFavoriteGroupService` 归默认组），或走 `runImportOperation` 但 `groupsJson` 传空
- SQLite 合并原语：`mergeSqliteDatabase`（`user_data_transfer_sqlite.dart`）——但**图片收藏不能走它**
- Cookie 分发：`_importCookies` 现成逻辑
- 账号字段适配：`_adaptSourceData` 现成逻辑
- 结果展示：`UserDataTransferResult(details/warnings)` 现成结构
- 已下载登记后由既有 `LocalLibrary` 读取：`_buildDownloadedEpisodeFiles`（`foundation/local_library_static.dart:199-235`）已能识别多章结构
- 无源条目的降级提示：`resolveOnlineTargetSpec` / `buildOnlineComicPage`（`pages/favorites/local_favorites.dart:123-194`）

**入口改造**：现有导入文件浏览器只列 `.picadata`（`pages/settings/app_settings.dart:3488`），需扩展到 `.venera` 并按扩展名分派；已下载另需一个「选择 venera 下载目录」的入口。

---

## 10. 用户决策（2026-12-05，已拍板）

| # | 问题 | 决策 |
|---|---|---|
| 1 | 已下载做不做 | **做**。用户指出 venera 与原项目一样是「直接丢下载目录」，故走**目录扫描重建**，不走 `local.db` 转换 |
| 2 | 图片收藏 `cover` 填什么 | **导入时扫描本地文件生成**（慢一点可接受） |
| 3 | 设置是否导入 | **不导**（没必要） |
| 4 | 自定义 JS 源怎么处理 | 待看源对照表后定（见 §13） |
| 5 | 是否做桌面端直读 venera 数据目录 | **不做**（用户会直接选择导入合并到现有数据） |

> 决策 5 意味着：**通道② 不实现**，只做通道①（`.venera` 包）＋ 已下载的「选目录扫描」。

---

## 11. 已下载实现路径（决策 1 展开）

### 11.1 好消息：目录结构同构，扫描器已能识别多章

venera 与 PicaKeep 的落盘结构对照（均为源码逐字取证）：

| 项 | venera | PicaKeep |
|---|---|---|
| 作品目录名 | `sanitizeFileName(title)`（`venera/lib/utils/io.dart:134-161`），重名加 `(1)` | 同思路（`_safeName(task.taskTitle)`） |
| 封面 | `cover.<ext>`（`venera/lib/network/download.dart:307`） | `cover.jpg` |
| 章节目录 | `getChapterDirectoryName(<章节 id>)`（`venera/lib/network/download.dart:212-217`） | `${index + 1}`（数字序号） |
| 页图 | `$index${ext}`，**index 从 0 起**（`download.dart:580`）→ `0.jpg,1.jpg,…` | `${page + 1}`，**从 1 起** → `1.jpg,2.jpg,…` |

**关键正面发现**：本仓 `_buildDownloadedEpisodeFiles`（`foundation/local_library_static.dart:199-235`）的逻辑是——

1. 列出条目目录的子目录；
2. 只保留**含可见图片**的子目录作为章节；
3. 按 `_naturalCompare` 自然排序后编号 `1..N`；
4. 若无子目录，则条目目录自身的图片作为第 0 章。

→ **venera 的「作品目录 + 章节子目录」会被正确识别为一本多章漫画**，章节顺序按目录名自然排序。
→ 页图 0-based 不影响：排序用自然比较（`0.jpg < 1.jpg < 2.jpg < 10.jpg`），显示顺序正确；只有「页码数值语义」差 1，不影响阅读。

### 11.2 坏消息：目录不会被当成「下载源」，除非有 `download.db`

本仓判断「一个目录是不是下载目录」只看一件事：

```dart
// foundation/local_library_static.dart:710-712
Future<bool> _isDownloadDirectoryAsync(String path) {
  return _fileExists(_joinPath(path, 'download.db'));
}
```

venera 的下载根**没有 `download.db`**，所以会被当作**图集源**扫描（`_scanAlbumSource` → `_scanLeafAlbumSource`），结果是**每个章节目录变成一个独立图集条目**，元数据全无——这正是与 §11.1 相反的坏路径。

### 11.3 因此实现方案：导入时生成 `download.db` 记录

不搬文件，只在 venera 下载根下建 `download.db` 并写入每个作品的记录：

| 字段 | 取值 |
|---|---|
| `id` | 需唯一且稳定：建议 `venera_<作品目录名>`（或目录名 hash）；避免与既有源 id 冲突 |
| `title` | 作品目录名 |
| `directory` | 作品目录名（相对下载根，单段名） |
| `time` | 目录 mtime |
| `size` | 目录大小估算（可空） |
| `json` | 最小 `DownloadedItem` 序列化（`CustomDownloadedItem`/`ScannedDownloadedComic`），至少含 `name`/`downloadedEps`/`chapters` |

写入后由既有 `LocalLibrary` 走「受管下载源」路径读取，`_buildDownloadedEpisodeFiles` 自动补章节。

### 11.4 Android 目录可达性：**推荐用户在 venera 侧迁移到公共目录**

**结论：venera 自带「换存储路径」功能，且是完整迁移（复制 + 删旧），所以 Android 上不必让本仓去啃 `Android/data`。**

venera 的入口与行为（源码逐字）：

| 项 | 事实 | 证据 |
|---|---|---|
| UI 入口 | 设置页「Storage Path for local comics」（显示当前路径、可复制）＋「Set New Storage Path」 | `venera/lib/pages/settings/app.dart:20-59` |
| Android 选择器 | `DirectoryPicker().pickDirectory()` → `AndroidDirectory.pickDirectory()?.path`（返回**真实路径**，不是 content URI） | `venera/lib/utils/io.dart:215-232` |
| 迁移方式 | `copyDirectoryIsolate(旧, 新)` **复制全部** → 写 `local_path` → `directory.deleteContents(recursive: true)` **删旧目录** → 更新内存 path | `venera/lib/foundation/local.dart:202-225` |
| 目标校验 | 必须**已存在**且**为空**，否则返回 `"Directory is not empty"` | `local.dart:203-208` |
| 权限 | venera 声明了 `MANAGE_EXTERNAL_STORAGE`（需用户授予「所有文件访问」） | `venera/android/app/src/main/AndroidManifest.xml` |

本仓侧同样声明了 `MANAGE_EXTERNAL_STORAGE`（`android/app/src/main/AndroidManifest.xml`），**读公共目录无障碍**。

> ⚠️ 为什么必须迁移：`/Android/data/<其他应用>/` 即使在 `MANAGE_EXTERNAL_STORAGE` 下也**不可访问**（Android 11+ 系统级限制），所以 venera 默认路径 `getExternalStorageDirectories()/local`（`local.dart:227-235`）本仓读不到。迁移到 `/storage/emulated/0/...` 后即可。

**因此推荐的操作路径（写进 UI 引导）**：

1. 在 venera 里：设置 →「Set New Storage Path」→ 选一个**公共目录下的空文件夹**（如 `/storage/emulated/0/PicaKeep/venera_local`）；
2. 等 venera 显示「Path set successfully」（它已自动复制完并删旧目录）；
3. 回到本仓，在「导入 venera」里选择该目录。

**要注意的副作用**（应写进引导文案）：

- 复制是**同步 isolate**，几百本漫画会卡很久，且**只有 loading 圈没有进度条**；
- 迁移完成后 venera **会删掉旧目录**，若中途失败可能新旧都残留（可重复执行，但目标目录必须重新清空）；
- 迁移后 venera 的 `local.db` 仍在其私有数据目录，本仓拿不到——但本仓**不需要它**（只靠目录扫描，见 §11.3）；元数据仍只有标题。

### 11.5 平台结论

| 平台 | 是否可行 | 做法 |
|---|---|---|
| **Android** | ✅ 可行 | 用户在 venera 侧迁移到公共目录 → 本仓读取（两边都有 `MANAGE_EXTERNAL_STORAGE`） |
| **Windows / Linux / macOS** | ✅ 可行 | venera 数据目录本身就在用户可读位置，直接选 |

> 均**不需要**本仓用 Shizuku/root 去读 `Android/data` —— 这条路径已由 venera 自己的迁移能力替代。

### 11.6 仍然存在的代价（无论走哪条路）

- **元数据只有标题**：作者、标签、来源、原始作品 id 全部丢失。原因见下条。
- **不做移动/复制**：本仓只登记记录、原地读取；用户若事后移动目录，记录会失效（与既有下载根行为一致）。
- **页图 0-based 与 1-based 的语义差**：显示顺序正确（自然排序），但若将来做「按页码跳转」类功能，需注意 venera 目录里 `0.jpg` 是第 1 页。

### 11.7 `local.db` 到底在哪（澄清：**不在下载目录**）

用户曾推测「`local.db` 是不是也丢在下载目录里、迁移时一起带走」。**核实结果：不是。**

venera 全部数据库都固定在 `App.dataPath`，与下载目录（`LocalManager().path`）**完全分离**：

| 文件 | 位置 | 证据 |
|---|---|---|
| `local.db` | `${App.dataPath}/local.db` | `venera/lib/foundation/local.dart:262` |
| `local_favorite.db` | `${App.dataPath}/local_favorite.db` | `venera/lib/foundation/favorites.dart:229` |
| `history.db` | `${App.dataPath}/history.db` | `venera/lib/foundation/history.dart:205` |
| `cache.db` | `${App.dataPath}/cache.db` | `venera/lib/foundation/cache_manager.dart:73` |
| `local_path`（仅记路径字符串） | `${App.dataPath}/local_path` | `venera/lib/foundation/local.dart:215` |

`App.dataPath = (await getApplicationSupportDirectory()).path`（`venera/lib/foundation/app.dart:84-85`）：

| 平台 | 实际路径 | 本仓可读性 |
|---|---|---|
| Android | `/data/data/com.github.wgh136.venera/files/local.db` | ❌ **无 root 不可读**（应用私有内部存储，`MANAGE_EXTERNAL_STORAGE` 也覆盖不到） |
| Windows | `%APPDATA%\com.github.wgh136.venera\local.db` | ✅ 可直接拷贝 |
| Linux | `~/.local/share/com.github.wgh136.venera/local.db` | ✅ |
| macOS | `~/Library/Application Support/com.github.wgh136.venera/local.db` | ✅ |

**关键推论**：

1. `setNewPath` 迁移时只复制**下载目录**并改写 `local_path`，**不搬运 `local.db`**——所以「迁移到公共目录」拿不到元数据；
2. `.venera` 导出包也不含 `local.db`（`venera/lib/utils/data.dart:32-35`）；
3. venera 另有 `externalStoragePath`（`getExternalStorageDirectory()`，`app.dart:86`），但**只用于写日志**（`venera/lib/foundation/log.dart:48`），不是数据库位置。

**因此元数据的获取能力按平台分化**：

| 平台 | 能否补全元数据 | 办法 |
|---|---|---|
| 桌面端 | ✅ 能 | 用户直接把 `local.db` 一起拷来，本仓解析 `comics` 表补 `download.db` 的 `json` 列（作者/标签/来源/原始 id） |
| Android | ❌ 不能 | 除非 root；只能接受「标题即元数据」 |

### 11.8 全通道排除：**没有任何官方导出/同步/迁移会带出 `local.db`**

逐通道核实（这是「Android 上元数据没救」的直接依据）：

| 通道 | 是否含 `local.db` | 证据 |
|---|---|---|
| **`.venera` 导出包** | ❌ | `venera/lib/utils/data.dart:32-35` 只 add `history.db` / `local_favorite.db` / `appdata.json` / `cookie.db`，再遍历 `comic_source/` |
| **WebDAV 同步**（手动 + 自动） | ❌ | `venera/lib/utils/data_sync.dart:133` 调的是同一个 `exportAppData(sync: true)`，文件清单不变 |
| **Headless `webdav up`** | ❌ | `venera/lib/headless.dart:39-50` → 同一 `exportAppData` 链路 |
| **换下载路径（迁移）** | ❌ | `venera/lib/foundation/local.dart:202-225` 只 `copyDirectoryIsolate(下载目录, 新目录)`，`local.db` 在 `App.dataPath` 根本不在复制源里 |
| **本地漫画导出 CBZ / PDF / EPUB** | ⚠️ 不是数据库导出 | `venera/lib/pages/local_comics_page.dart:438-465`、`utils/cbz.dart:188`：把**漫画内容**转成文件，只针对选中的作品，跟元数据库无关 |

**结论**：venera 侧**不存在**「导出 `local.db`」的功能。Android 上想拿它只有 root 直读
`/data/data/com.github.wgh136.venera/files/local.db`（`MANAGE_EXTERNAL_STORAGE` 覆盖不到 `/data/data`）。
`adb backup` 名义上可能（Manifest 未声明 `allowBackup`，默认 true），但 Android 12+ 已实质不可靠，不作为方案。

> 所以：**Android 用户走本功能时，元数据只能是标题**——这不是实现取舍，是 venera 没给通道。桌面端用户可自行拷贝 `local.db` 获得完整元数据。

> 补充佐证：venera 自己有「Restore local downloads」（从下载目录重建 `local.db`，`venera/doc/import_comic.md:8-19`），说明**目录是元数据的降级来源、`local.db` 才是权威来源**——我们要做的正是这个反向重建。

### 11.9 「各源怎么分类」——已下载无源信息，其余三个生态有

用户问：没有元数据的话，各源怎么分类？是不是每本漫画目录下有元数据？

**核实结论：作品目录下没有任何元数据文件，元数据全在 `local.db`。**

| 检查点 | 结果 | 证据 |
|---|---|---|
| 下载时是否写元数据文件 | ❌ 只写封面和页图 | `venera/lib/network/download.dart:307-308`（`cover.<ext>`）、`:580-581`（页图） |
| 是否有 `metadata.json` / `ComicInfo.xml` | 仅**导出 CBZ 时**生成，不是下载产物 | `venera/lib/utils/cbz.dart:243-247`（导出流程内） |
| 目录名是否含源/id | ❌ 只有 `sanitizeFileName(title)` | `venera/lib/utils/io.dart:186-196` |

**因此四个生态的「源分类能力」分化明显**：

| 生态 | 源信息在哪 | 导入后能否按源分类 |
|---|---|---|
| **收藏** | 收藏夹表 `type` 列 | ✅ **能**（映射到本仓 `FavoriteType`，§5 有完整表） |
| **历史** | `history.type` 列 | ✅ **能**（注意与收藏用两张映射表） |
| **图片收藏** | `image_favorites.source_key` 列（字符串） | ✅ **能**（甚至比收藏更直接，是 key 而非数值） |
| **已下载** | ❌ 只在 `local.db.comics.comic_type`，而 `local.db` 拿不到 | ❌ **不能** |

**已下载的分类建议**：

不要把导入作品伪造进某个具体源（如假装是 `jm`）——那会让「更新信息」「重新下载」等操作打到错误的接口。
推荐用本仓既有的「自定义来源」机制标记为一个独立来源：

```dart
// foundation/download_model.dart:1134 / 1231-1232
CustomDownloadedItem(
  id: 'venera_<作品目录名>',
  name: <作品目录名>,
  sourceKey: 'venera_import',
  sourceName: 'Venera 导入',   // 已下载页按此显示
  downloadedEps: [...],
  ...
)
```

效果：
- 在「已下载」页显示为来源 **「Venera 导入」**，与其它源可区分；
- `sourceKey` 非空 → `parseDownloadedItemRecordData` 走 `CustomDownloadedItem` 分支（`download_model.dart:213`），不会误判成其它源；
- 不做「更新信息」（该来源无在线实现）——与现有无源条目的降级行为一致。

> 桌面端若同时提供 `local.db`，则**可以**按 `comic_type` 精确还原各源（该列就是 `sourceKey.hashCode`），此时可改用真实源标识而不是 `venera_import`。

---

## 12. 图片收藏 `cover` 列（决策 2 展开）

`cover` 在本仓是 `TEXT NOT NULL`，且语义是**图片文件路径**（`foundation/image_favorites.dart:32-41` 把 `row["cover"]` 直接当 `imagePath`）。venera 侧没有本地路径（只有 `imageKey`）。

按用户决策「导入时扫描生成」，流程为：

1. 逐条取 venera 的 `(id, ep, page)`；
2. 在**用户指定的下载根**里按 `id` 定位作品目录、按 `ep` 定位章节目录、按页序定位图片文件；
3. 命中 → 写真实路径；未命中 → 需要兜底策略。

⚠️ **两个未验证点（必须在实现前确认）**：

- **`id` 能否对上目录**：venera 的 `image_favorites.id` 是**作品 id**（源侧 id），而下载目录名是**标题**，两者不同。要靠 `local.db` 或 `download.db` 做桥接——但前者不在包里、后者本仓要先生成（§11.3）。所以**必须先做已下载登记，图片收藏扫描才可能命中**，顺序依赖。
- **`page` 基准**：venera 的 `page` 是 1-based（JSON 内），本仓 `page` 也是 1-based（写入时 `identity.page + 1`）；但 venera 的**文件名**是 0-based。定位文件时需要 `文件名 = page - 1`，不是 `page`。

**兜底策略建议**：未命中时写一个不可能存在的占位路径（如空串）会违反 `NOT NULL`；更合理的是**跳过该条并记 warning**，或把 `cover` 改为可空（需迁移）。**需在实现计划中定稿**。

---

## 13. 源对照表（决策 4 展开）
### 13.1 本仓实际具备在线源的清单（源码取证）

`lib/comic_source/built_in/` 只有 **6 个**内置源：`picacg`、`ehentai`、`jm`、`komiic`、`nhentai`、`pixiv`。

有类型显示名、但**无在线源实现**的类型（`foundation/local_favorites.dart:119-136`）：

| 类型 | 显示名 | 本仓有无在线源 |
|---|---|---|
| `3` hitomi | Hitomi | ❌ |
| `4` htManga（绅士漫画/wnacg） | 绅士漫画 | ❌ |
| `7` copyManga（拷贝漫画） | 拷贝漫画 | ❌ |
| 自定义 `'baozi'` | 包子漫画 | ❌ |
| 自定义 `'ikmmh'` | 爱看漫 | ❌ |

`resolveOnlineTargetSpec` 的注释直接写明（`lib/pages/favorites/local_favorites.dart:179-180`）：

> `// hitomi / htmanga / copyManga / komiic / 自定义源：项目内无网络层。`（注：komiic 现已补上，其余仍成立）

### 13.2 venera 侧常见源 key

venera 的源**不是内置**，由用户配置的远程 `index.json` 决定（默认 `https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/index.json`，`venera/lib/foundation/appdata.dart:370-371`）。代码中能确证的内置映射只有 6 个（`venera/lib/foundation/favorites.dart:124-134`）：

`picacg`、`ehentai`、`jm`、`hitomi`、`wnacg`、`nhentai`

其余（拷贝漫画、包子漫画、Komiic 等）来自用户自装源，key 以用户实际安装为准——本机真实 PicaComic 库中出现过 `copy_manga`(557997769)、`Komiic`(637999886)、`baozi`(233488852)。

> **结论：无法预先给出「venera 一定有哪几个源」的完整清单**——它取决于用户装了哪些源。能给的只有「本仓能打开哪几个」。

### 13.3 交集与差集

| 源 key | 本仓 | venera | 导入后表现 |
|---|---|---|---|
| `picacg` | ✅ 内置 | ✅ | 可打开 |
| `ehentai` | ✅ 内置 | ✅ | 可打开 |
| `jm` | ✅ 内置 | ✅ | 可打开 |
| `nhentai` | ✅ 内置 | ✅ | 可打开 |
| `komiic` | ✅ 内置 | 用户自装 | 可打开 |
| `pixiv` | ✅ 内置 | ❌（无内置 Pixiv 源） | — |
| `hitomi` | ❌ | ✅ | **显示名正常，点开提示「来源暂不支持在线打开」** |
| `wnacg`（绅士漫画） | ❌ | ✅ | 同上 |
| `copy_manga`（拷贝漫画） | ❌ | 用户自装 | 同上 |
| `baozi`（包子漫画） | ❌ | 用户自装 | 同上 |
| 其他任意 JS 源 | ❌ | 用户自装 | 同上（显示名为 null → 回退 "Other"） |

### 13.4 推荐策略：静默保留原 `type`，不额外弹提示

理由（本仓已有成熟的降级机制，不需要为导入新增一套）：

1. 收藏条目**能正常显示**（标题/作者/封面/标签都在库中）；
2. 点开时已有明确文案：`'该条目没有本地下载，且其来源暂不支持在线打开'`（`lib/pages/favorites/local_favorites.dart:536`）；
3. 若该条目**有本地下载**，则会直接打开本地阅读，不受源缺失影响；
4. 额外在导入结果的 `details` 里统计一句：「其中 N 条来自本应用暂不支持的来源（可在启用对应源后打开）」，让用户知情但不阻断。

> 这样既不写死「未知来源」误导用户（显示名是对的），也不在导入时打断流程。

---

## 11. 证据索引

| 结论 | 证据 |
|---|---|
| venera 导出包不含 `local.db` | `venera/lib/utils/data.dart:26-43` |
| venera 收藏夹表结构 | `venera/lib/foundation/favorites.dart:523-536` |
| venera history 表结构 | `venera/lib/foundation/history.dart:207-221` |
| venera image_favorites 表结构 | `venera/lib/foundation/image_favorites.dart:228-241` |
| venera local.db/comics 表结构 | `venera/lib/foundation/local.dart:265-279` |
| venera 的 `ep/page` 0→1 换算口径 | `venera/lib/utils/data.dart:226` |
| 本仓收藏夹表结构 | `foundation/local_favorites_folders.dart:165-174` |
| 本仓 history / image_favorites 表结构 | `foundation/history.dart:375-410` |
| 本仓导入入口与锁 | `foundation/user_data_transfer.dart:565-567` |
| 本仓设置导入（对象格式跳过） | `foundation/user_data_transfer.dart:941-953` |
| 本仓数据库合并 | `foundation/user_data_transfer_sqlite.dart` |
| 本仓 Cookie 分发 | `foundation/user_data_transfer.dart:1452-1475` |
| 本仓账号字段适配 | `foundation/user_data_transfer.dart:1526-1553` |
| 导入文件选择器只列 `.picadata` | `pages/settings/app_settings.dart:3488` |
| 分组唯一写者与默认组 | `docs/架构/favorites.md` §1-2 |
| 设置 231 槽与白名单 | `docs/架构/settings.md` |

---

## 14. 三方导出包对比（纠正「Pica 能全量迁移」的前提）

> 背景：用户提出「venera 的导入导出没啥意义，不能像 Pica 一样迁移到任意一端使用全部数据」。核实后发现**前提有偏差**：Pica 系的导出同样不含下载，且 PicaComic ↔ PicaKeep 之间**设置本来就不互通**。

### 14.1 三方导出包实际内容

| 内容 | venera `.venera` | PicaComic `.picadata` | PicaKeep `.picadata` |
|---|---|---|---|
| 设置 | ✅ `appdata.json`（**对象**格式） | ✅ `appdata`（**数组**） | ✅ `settings`（**数组 231 槽**） |
| 收藏 | ✅ `local_favorite.db` | ✅ | ✅ ＋ 分组元数据 `local_favorite_groups.json` |
| 历史 | ✅ `history.db` | ✅ | ✅ |
| 图片收藏 | ✅ 在 `history.db` 内 | ✅ 在 `history.db` 内 | ✅ 在 `history.db` 内 |
| Cookie | ✅ `cookie.db`（1 份） | ✅ `cookies.db`（1 份） | ✅ `cookies.db`（1 份） |
| 账号 | ✅ `comic_source/*` | ✅ | ✅ |
| 查询收藏/屏蔽词 | ❌ 无此功能 | ✅ `favoriteTags` / `blockingKeywords`（object 内） | ✅ `query_collections.json` |
| **下载记录** | ❌ `local.db` **不在包内** | ❌ | ❌ |
| **漫画文件** | ❌ | ❌ | ❌ |

**证据**：

- PicaKeep 导出清单：`foundation/user_data_transfer.dart:323-328`（`_sharedFiles`）＋ 同文件头注释 `:8-18` 明确写「不含下载时」；
- `includeDownloads` **恒为 false 且只打印一句说明**：`user_data_transfer.dart:436-439`，注释原文「下载数据量大（实测原始库 507 MB），且按需求排除」；
- **PicaComic ↔ PicaKeep 设置也不互通**：`user_data_transfer.dart:1-4` 原文「在**收藏 / 历史 / cookie / 账号 / 屏蔽词 / 收藏标签**上互通；**设置不互通**」；
- venera 导出清单：`venera/lib/utils/data.dart:26-43`。

### 14.2 结论：**没有任何一方存在「一键全量迁移」**

| 迁移组合 | 数据面 | 文件面 | 完整度 |
|---|---|---|---|
| PicaComic → PicaComic | ✅ 全通（含设置） | ❌ 需手动搬下载目录 | 高 |
| PicaComic → PicaKeep | ✅ 收藏/历史/cookie/账号/屏蔽词/收藏标签；❌ 设置 | ❌ 需手动搬 | 高 |
| **venera → PicaKeep（本功能）** | ✅ 收藏/历史/图片收藏/cookie/账号；❌ 设置（对象格式） | ⚠️ 目录扫描重建（元数据弱） | **中高** |

> 「全部数据」这个说法在三方都不成立——**下载记录与漫画文件从来不在任何导出包里**，Pica 系迁移同样要用户自己搬下载目录。差别只在：同分支迁移时设置能带，跨分支（venera）设置带不了。

### 14.3 那 venera 导入的真实价值在哪

按用户已确认的两个「不导」（设置不导、元数据只要标题），剩下的恰恰是**用户最难重建的部分**：

| 数据 | 重建成本 | 能否迁 |
|---|---|---|
| 收藏夹 + 收藏条目（含自定义源，因 `hashCode` 天然对齐） | 极高（一条条点） | ✅ |
| 阅读历史与进度 | 极高 | ✅ |
| 图片收藏（单页级，含 JSON 里的章节/页信息） | 极高 | ✅ |
| 各源登录 Cookie / 账号 | 高（要重新登录，部分源需代理） | ✅ |
| 已下载的漫画文件 | 高（要重新下载，流量与时间） | ✅ 目录扫描（文件本身就在盘上） |
| 设置 | 低（重设几分钟） | ❌ 用户已定不导 |
| 已下载的来源/作者/标签 | 中（可在源站重查） | ❌ 无通道（§11.8） |

**所以「完整迁移」= 三层叠加，不是单一导出包**：

1. **数据层**：`.venera` 包导入（收藏/历史/图片收藏/Cookie/账号）；
2. **文件层**：venera 侧迁移下载目录到公共位置 → 本仓扫描重建 `download.db`；
3. **增强层（可选）**：桌面端提供 `local.db` → 补全已下载的作者/标签/来源。

三层做完，除「设置」和「已下载的部分元数据」外，其余全部可用——这与 Pica 系迁移的实际效果相当。

---

## 15. 根本设计差异：`download.db` 在目录内 vs `local.db` 在应用区

> 用户指出：「Pica 把已下载数据库丢外面了，可以随便移动和备份」。**核实成立，且这是两边最本质的差异。**

### 15.1 落位对比

| 项 | PicaComic / PicaKeep | venera |
|---|---|---|
| 下载记录库 | **`<下载根>/download.db`** | **`App.dataPath/local.db`** |
| 下载根可配置 | ✅ `settings[22]`，可指向任意目录（含公共目录） | ✅ `LocalManager().path`，`local_path` 文件记住 |
| **记录库是否随下载目录移动** | ✅ **在目录内，搬目录即一起走** | ❌ **在应用数据目录，搬目录不动它** |
| 备份一个"下载体系" | 复制下载目录 = 记录＋文件，**自包含** | 复制下载目录 = 只有文件；记录留在 `App.dataPath` |
| Android 用户能否拿到记录库 | ✅ 下载目录用户可选（公共目录可访问） | ❌ `App.dataPath` 是 `/data/data/...`，**无 root 拿不到** |

证据：
- 本仓：`final nextDbPath = "$path/download.db";`（`foundation/download.dart:379`），`path` 由 `settings[22]` 解析（`effectiveConfiguredDownloadRoot`，`:335`）
- venera：`_db = sqlite3.open('${App.dataPath}/local.db')`（`venera/lib/foundation/local.dart:262`），`dataPath` 与下载路径完全独立（`venera/lib/foundation/app.dart:84-86`）

### 15.2 这个差异意味着什么

**Pica 系把「下载目录」设计成一个自包含的数据单元**：用户把整个目录复制到新设备/新位置，记录和文件一起走，`settings[22]` 指过去就完整可用。这就是用户说的「可以随便移动和备份」。

**venera 把「文件」和「记录」拆开放**：目录只有图片，元数据锁在应用区。结果是——
- 桌面端：还能去 `%APPDATA%\com.github.wgh136.venera\local.db` 捞（两处都要搬）；
- Android：**元数据在物理上不可迁移**，不是我们不做，是它没放在可迁移的位置。

### 15.3 对本功能的定位：**逆向补偿 venera 的设计缺陷**

我们的「扫描目录 → 重建 `download.db`」不是权宜之计，本质是**把 venera 拆散的两半重新合成一个自包含单元**：

```text
venera: [下载目录: 只有图片]  +  [私有区: local.db 元数据]   ← 两处分离、后者不可迁移
本仓:   [下载目录: 图片 + download.db 记录]                  ← 合并为一处、可整体搬走
```

迁移完成后，用户在本仓里得到的下载目录**重新变成可移动/可备份的单元**——这比 venera 原状态更好。

> 反向启示（写入架构约束时应保留）：**不要为了任何理由把 `download.db` 搬出下载根**。Pica 系「目录即完整单元」是可迁移性的根基，也是这次能补偿 venera 的前提。

---

## 16. 已下载的源恢复：跨生态「标题桥接」

> 用户质疑：「可以导入但分不清这些漫画都是什么源的，后面也没有相关的匹配和在线详情页」。**这是纯目录扫描方案的真实软肋。但同一份 `.venera` 包里恰好带着解药。**

### 16.1 解药：三个生态里有 `id` + 源 + 标题

| 生态 | 作品 id | 源 | 标题 | 证据 |
|---|---|---|---|---|
| 收藏 | ✅ `id` | ✅ `type` | ✅ `name` | `venera/lib/foundation/favorites.dart:47-56`（`FavoriteItem.fromRow`） |
| 历史 | ✅ `id` | ✅ `type` | ✅ `title` | `venera/lib/foundation/history.dart:111-124` |
| 图片收藏 | ✅ `id` | ✅ `source_key` | ✅ `title` | `venera/lib/foundation/image_favorites.dart:179-212` |

而**下载目录名就是标题**（`sanitizeFileName(title)`，`venera/lib/utils/io.dart:186-196`）。两者可以反向对上。

### 16.2 匹配算法

```text
1. 建索引：对每个已导入的收藏/历史条目 (title, id, type)
   key = veneraSanitize(title)        // 复刻 venera 的 sanitizeFileName 规则
   索引[key] += (id, type, title)

2. 对每个下载目录名 dirName：
   a) 先试精确：index[dirName]
   b) 若形如 "xxx(1)"：剥后缀再试 index[xxx]
   c) 若目录名被截断：用 index 里以 dirName 为前缀的条目做唯一候选

3. 判定：
   - 唯一命中  → 恢复真实 (id, type)，写入 download.db 的 json.sourceKey
   - 多个命中  → 同标题不同源，记 warning + 取第一个（或降级）
   - 未命中    → 降级 sourceKey = 'venera_import'
```

**必须复刻 venera 的命名规则**（两边不同，不能用自己的 `_safeName`）：

| 规则 | venera `sanitizeFileName` | 本仓 `_safeName` |
|---|---|---|
| 非法字符 `<>:"/\|?*` | 替换为**空格** | 替换为**下划线** |
| trim | ✅ | ❌ |
| 结尾 `.` | 循环删除 | ❌ |
| 长度上限 | 255 **字符** | 240 **字节** |

证据：`venera/lib/utils/io.dart:134-161` vs `lib/foundation/online_download_manager.dart:3501-3508`。
重名后缀 `(N)` 的生成顺序是「先加后缀、再 sanitize」（`venera/lib/utils/io.dart:186-196`）。

### 16.3 恢复之后能做什么

| 恢复结果 | 在线详情页 | 更新信息 | 重新下载/补缺页 |
|---|---|---|---|
| 命中**本仓支持的 6 源**（picacg/ehentai/jm/nhentai/komiic/pixiv） | ✅ 直接可打开 | ✅ | ✅ |
| 命中**本仓无源的源**（hitomi/wnacg/拷贝/包子…） | ❌（提示「来源暂不支持在线打开」） | ❌ | ❌ |
| 未命中（降级 `venera_import`） | ❌ | ❌ | ❌ |

> 所以「匹配」解决的是**来源标识**，能否打开仍受 §13 的源对照表约束。但至少：正确的来源名、正确的 id、可关联到收藏/历史，都已经拿回来了。

### 16.4 三层兜底（按可用性排序）

| 层 | 数据来源 | 精度 | 可用平台 |
|---|---|---|---|
| **L1 权威** | venera `local.db.comics`（`comic_type` + `id`） | 100% | 桌面端（用户可拷）；Android 需 root |
| **L2 桥接** | 包内收藏/历史/图片收藏的 `(title, id, type)` → 按目录名匹配 | 高（取决于收藏/历史覆盖率） | **全平台**（数据就在包里） |
| **L3 降级** | 无匹配 → `sourceKey = 'venera_import'` | 0 | 全平台 |

**L2 是这次的关键设计**：它让 Android 用户也能恢复大部分来源，而不必依赖拿不到的 `local.db`。

### 16.5 覆盖率预期与风险

- **覆盖率取决于用户习惯**：下载的作品若曾收藏或阅读过，`history`/`favorite` 里就有记录 → 能匹配；纯下载不阅不藏的，匹配不到。
- **同名歧义**：不同源的同名作品会撞车。建议记 warning 让用户可查，不静默选错。
- **标题被源更新过**：收藏里的 `name` 可能是后来刷新的标题，与下载时的目录名不一致 → 匹配失败。可用「前缀/相似度」做二级兜底，但要设阈值，避免误配。
- **绝不做的事**：不要拿标题去**在线搜索**自动绑定源。准确率不可控，误绑后用户点开是另一部作品，比不绑定更糟。若要做，必须让用户逐条确认。

> 结论：用户担心的「分不清源」**有解且成本不高**——L2 桥接可直接复用已导入的收藏/历史数据，不需要联网、不需要 `local.db`。它应作为 P3（已下载）的**必做子项**，而不是可选优化。

---

## 17. 「没覆盖到的怎么办」——诚实结论：没有魔法，只有降级 + 人工

> 承接上节。L1 + L2 之后仍有剩余，必须回答「剩下的怎么办」。

### 17.1 先把「没覆盖到」拆成两类，性质完全不同

| 类型 | 成因 | 是否算损失 |
|---|---|---|
| **A. 本来就没有源** | venera 的本地导入漫画（`comic_type = 0`，`venera/lib/foundation/local.dart:91`），或用户手工放入目录的文件 | ❌ **不是损失**——它本来就没有在线详情页，降级为 `venera_import` 是**正确行为** |
| **B. 有源但记录缺失** | ① 下载过但从未收藏/阅读 → 包里无条目；② 收藏标题后来被刷新，与下载时目录名不一致；③ 同名多源撞车无法判定 | ✅ **是真损失**，需要兜底 |

> 所以「没覆盖」不等于「失败」——先要能区分 A/B，否则会为了补救 A 类做一堆无用功。

### 17.2 还能从哪里挖源信息？——逐项排除

| 潜在线索 | 是否可用 | 证据 |
|---|---|---|
| venera `local.db` | ⚠️ 桌面可用 / Android 不可 | §11.8 |
| 下载目录/文件本身 | ❌ 只有图片与封面 | §11.9 |
| **venera `logs.txt`** | ❌ **不含源信息，且日志机制本身极简** | `venera/lib/foundation/log.dart`：单文件 `logs.txt`、内存仅留 `maxLogNumber = 500` 条、每条截断 `maxLogLength = 3000` 字符、只记 error/warning（info 仅 debug 打印）、**无轮转/无分文件/无脱敏**。`network/download.dart` 的 `Log.error` 全是失败信息，**无 `sourceKey`/`comicId`**；`Log.info("Download", …)` 只有一处归档地址，也不含作品身份 |
| 图片 EXIF | ❌ 下载是原始字节直写，无源标识 | `download.dart:580-581` `writeAsBytes` |
| `downloading_tasks.json` | ❌ 只含**未完成**任务，且在 `App.dataPath`（Android 不可读） | `local.dart:532` |
| 页数/页图命名/目录结构 | ❌ 所有源完全一致 | — |

**结论：除了 `local.db` 与包内收藏/历史，没有任何自动线索能恢复剩余条目的源。** 这不是实现取舍，是信息本身不存在。

### 17.3 剩余的兜底手段（按可行性排序）

| 手段 | 效果 | 成本 | 建议 |
|---|---|---|---|
| **D1 降级 `venera_import`** | 可看、可管理、可删；无在线能力 | 0（已含在 P3） | ✅ **必做**，作为默认落点 |
| **D2 导入结果明确报告覆盖率** | 用户有预期，不会「悄悄变无名」 | 极低 | ✅ **必做**：details 里写「已识别 N 本 / 未识别 M 本（显示为 Venera 导入）」 |
| **D3 用户侧：重新下载覆盖** | 用户在源里搜到该作品重新下载，本仓按 id 建新记录，用户删掉旧无名条目 | 0 开发 | ✅ 写进引导说明即可 |
| **D4 手动关联（新功能）** | 用户在本地详情页指定「源 + id/链接」，校验标题后绑定 | 中高（UI + 校验 + 收藏/历史/封面关联迁移） | ⏳ 后续增强，首期不做 |
| **D5 在线搜索自动匹配** | 拿标题遍历各源搜索 | 高且不可靠 | ❌ **不建议**：误绑比不绑更糟（§16.5） |

### 17.4 为什么 D4「手动关联」不是小改动

它不是「改一个字段」那么简单，一次绑定要同时处理：

1. `download.db` 的 `json.sourceKey` / `sourceName`（否则详情页仍认不出源）；
2. 可能的 `id` 变更（`venera_import` 生成的 id 不是真实作品 id，改名会影响收藏/历史的外键式引用）；
3. 封面归属（本仓有 `cover_lifecycle/ledger.db`，封面按业务身份登记，换身份要迁移）；
4. 收藏/历史里可能已存在同名条目（要合并还是并存）；
5. 失败回滚（拉详情失败时不能留下半绑定状态）。

> 因此建议：**首期把 D1+D2+D3 做好**（零额外风险、用户有预期），D4 若确有需求再单独立项。不要为了「看起来完整」而在首期塞入高风险的半成品关联。

### 17.5 给用户的预期管理文案（建议直接用于导入结果）

```text
已下载：扫描到 128 本
  · 已恢复来源 103 本（依据：收藏/历史中的作品记录）
  · 未能识别 25 本，显示为「Venera 导入」（不影响阅读与管理）
    其中可能包含本地导入的无源漫画；如需在线详情，可在原应用中重新下载该作品
```

---

## 18. 方案增补：按「语种类别」反搜 + 标题相似度（用户提出）

> 用户提出：NH/EH 的标题是英文/罗马音、Pica/JM 是日文，可以「按两类反搜匹配相似度」。**实测验证：方向成立，但两类并非铁板一块，必须当"搜索优先级"而非硬过滤。**

### 18.1 实测：各源标题语种分布（本机真实 PicaComic 库，按 type 抽样）

| 源 | 样本 | 拉丁字母为主 | 日文（含假名） | 汉字为主（中日难分） | 其它 |
|---|---|---|---|---|---|
| **JM** (type=2) | 382 | 2 (0.5%) | **371 (97.1%)** | 9 | 0 |
| **EH** (type=1) | 29 | **22 (75.9%)** | 3 | 3 | 1 |
| **NH** (type=6) | 131 | **69 (52.7%)** | 8 | **54 (41.2%)** | 0 |
| **Pica** (type=0) | 9 | 0 | **7 (77.8%)** | 1 | 1 |

**读出的三件事**：

1. **JM 是最干净的信号**（97% 日文）——JM 保存的是发布页原名，几乎不汉化；
2. **EH 较干净**（76% 拉丁）——罗马音标题为主；
3. **NH 只有 53% 拉丁、41% 是汉字为主**——NH 标题普遍被汉化组改写，常带 `[Chinese] [某某汉化组]` 后缀（例：`(C96) [TOHOORIN ...] Tonikaku Sex Shitai [Chinese] [绅士仓库&Lolipoi联合汉化]`）。**「NH=英文」这条假设不成立一半**。
4. Pica 样本仅 9 条，方向与 JM 一致（日文），但不足以定论。

### 18.2 因此「两类」只能当搜索优先级

```text
标题含假名（日文） → 优先搜：JM、Pica   次搜：EH、NH
标题以拉丁为主     → 优先搜：EH、NH     次搜：JM、Pica
标题汉字为主       → 无法判语言，四个源都搜（或只搜有中文标题的源）
```

**不要做硬过滤**：一旦按语言排除源，41% 的 NH 汉字标题、少量 EH 汉字标题会永远搜不到。

### 18.3 技术可行性与风险

| 维度 | 评估 |
|---|---|
| 本仓搜索能力 | ✅ 各源均实现 `search`，可复用 `ComicSource` 接口 |
| 是否需要联网 | ✅ 是。断网时该功能不可用，**不能作为导入的必要步骤** |
| 耗时 | 128 本 × 最多 4 源 ≈ 512 次请求；按每源限速会很久 |
| 风控 | ⚠️ 连续搜索可能触发源站限流/封禁，需节流与退避 |
| 标题归一化 | ⚠️ 必须先剥掉 `[汉化组]`、`(C96)`、`[Chinese]`、`[DL版]`、`[中国翻译]` 等噪声，否则相似度失真 |
| 同名歧义 | ⚠️ 同人本标题高度相似，容易匹配到同一系列的另一本 |
| 误绑代价 | ⚠️ 用户点开看到的是别的作品，比"不绑定"更糟 |

### 18.4 建议的落地形态：**导入后的可选后台任务，而非导入内同步**

| 阶段 | 做什么 | 是否阻塞导入 |
|---|---|---|
| 导入时 | L1（local.db）＋ L2（收藏/历史标题桥接） | 否（本地计算，快） |
| 导入完成 | 报告「已识别 N / 未识别 M」，提供「尝试在线识别」入口 | — |
| 用户点击后 | 后台任务：按 §18.2 逐本反搜 → 归一化 → 相似度打分 | 否（可取消、可断点续） |

**置信度分档**（关键，用来控制误绑）：

| 相似度 | 唯一候选 | 处理 |
|---|---|---|
| ≥ 0.90 | 是 | ✅ 自动绑定，标记「自动匹配」 |
| 0.70 ~ 0.90 | 是 | ⚠️ 列为候选，**用户逐条确认**后才绑定 |
| < 0.70 或 多候选 | — | ❌ 不绑定，保持 `venera_import` |

> 这样既利用了「语种先验」把搜索面从 4 源降到 2 源，又把误绑风险压在「高置信度 + 唯一候选」这两个条件同时成立的情况下。

### 18.5 与 D4（手动关联）的关系

两者互补，**不是二选一**：

- **§18 的在线反搜**：批量、自动，解决「80% 都能猜出来」的长尾；
- **D4 手动关联**：单条、精确，解决「搜不到 / 猜错」的尾巴。

建议排期：**§18 先做**（批量收益大、用户已有此诉求），D4 作为补充入口后置。

> 成本重估：§18 ≈ 3~4 人日（搜索编排 + 归一化 + 相似度 + 置信度 UI + 节流）；D4 ≈ 3~4 人日（含 id/封面/收藏关联迁移）。两者都做 ≈ 6~8 人日。

---

## 19. 用户补充决策（2026-12-05 晚）：非本仓源统一标「自定-源名」

> 用户原话：「除了已有的源其他的直接标自定-源的名字，就不占用现有的了吧，或是即使占有也直接往后面排一点吧」

### 19.1 决策

**本仓已内置在线源的 6 个 key（`picacg` / `ehentai` / `jm` / `komiic` / `nhentai` / `pixiv`）照常映射；其余 venera 源一律标为「自定-<源名>」，不占用本仓现有的枚举值（3 hitomi / 4 htManga / 7 copyManga / 8 komiic / 9 pixiv）。**

这**取代**了 §5 中「venera 的 3→本仓 3、4→4、7→7」的映射（见 §19.4 修订说明）。

### 19.2 落库形态

| 维度 | 取值 |
|---|---|
| `sourceKey` | `custom_<veneraKey>`（如 `custom_hitomi`、`custom_wnacg`、`custom_copy_manga`、`custom_baozi`） |
| 收藏/历史 `type` | `'custom_<veneraKey>'.hashCode` |
| 显示名 | 「自定-<中文源名>」（如「自定-Hitomi」「自定-绅士漫画」） |
| 已下载 | `CustomDownloadedItem.sourceKey = 'custom_<key>'`、`sourceName = '自定-<中文源名>'` |

**为什么用 `custom_` 前缀**：本仓 `customDownloadedFavoriteType` 已有约定——`sourceKey.startsWith('custom_')` → `FavoriteType(sourceKey.hashCode)`（`foundation/download_model.dart:1079-1082`）。沿用它，不新增机制、不碰公共接口。

**为什么不占用 3/4/7**：这三个枚举虽有显示名，但本仓**没有对应在线源实现**（`resolveOnlineTargetSpec` 注释明确，`pages/favorites/local_favorites.dart:179-180`）。占用了反而制造"看着像 Hitomi、点开却打不开"的混淆；用 `custom_` 前缀能诚实表达"这是外部导入的来源，本仓未内置"。

### 19.3 源名映射（veneraKey → 中文显示名）

| veneraKey | 显示名 |
|---|---|
| `hitomi` | 自定-Hitomi |
| `wnacg` | 自定-绅士漫画 |
| `copy_manga` | 自定-拷贝漫画 |
| `baozi` | 自定-包子漫画 |
| `ikmmh` | 自定-爱看漫 |
| 其他任意 key | 自定-<原 key>（不做翻译） |

> 若 `custom_<key>.hashCode` 恰好落在现有枚举值上（概率极低），按用户指示「往后面排一点」——实际做法：检测碰撞后改用 `custom_<key>_2` 之类的稳定后缀，**不覆盖既有枚举**。实现时加一条断言/单测即可。

### 19.4 对 §5 映射表的修订

原 §5 表格中下列三行**作废**，以本节为准：

| 原写法（作废） | 现写法 |
|---|---|
| venera `3` hitomi → PicaKeep `3` | venera `'hitomi'.hashCode` → `custom_hitomi` |
| venera `4` wnacg → PicaKeep `4` | venera `'wnacg'.hashCode` → `custom_wnacg` |
| venera `7` copy_manga → PicaKeep `7` | venera `'copy_manga'.hashCode` → `custom_copy_manga` |

**保留不变**：`picacg`/`ehentai`/`jm`/`nhentai`/`komiic`/`pixiv` 的映射照旧（其中 `komiic` 本仓有内置源，故映射到 `8` / `'Komiic'.hashCode` 而非 `custom_`）。

### 19.5 需要新增的显示名支持

本仓现有 `_favoriteSourceDisplayName`（`foundation/local_favorites.dart:119-136`）只认 7/8/9 与 `copy_manga`/`Komiic`/`ikmmh`/`baozi`，**不认 `custom_` 前缀**。要让 UI 显示「自定-XXX」，需在读取侧加一层：

```dart
// 方向性示意，具体落点由实施计划定
String? displayNameForKey(String sourceKey) {
  if (!sourceKey.startsWith('custom_')) return null;
  final raw = sourceKey.substring(7);
  const cn = {'hitomi': 'Hitomi', 'wnacg': '绅士漫画',
              'copy_manga': '拷贝漫画', 'baozi': '包子漫画', 'ikmmh': '爱看漫'};
  return '自定-${cn[raw] ?? raw}';
}
```

⚠️ 这是**读取侧**改动，会影响既有 `custom_` 数据的显示（现有自定义源也会从 "Other" 变成 "自定-xxx"）。实施计划必须评估该影响面，或改为只对导入时写入的已知 key 生效。

---

## 20. 重大更正记录（2026-12-05）：`ep`/`page` 基准判断被证伪

### 20.1 原错误结论

本文档旧版 §4.2 / §4.3 写：

> 本仓 `history.ep`/`history.page` 是 **0-based**，转换需 `pk = venera - 1`；`image_favorites.page` 写入时 `+1`。

### 20.2 复核结论：**错误，已作废**

**本仓 `history.ep` / `history.page` 是 1-based；`0` 只是「从头/未读」的哨兵值。venera 也是 1-based。换算规则：同值直接搬，不做 ±1。**

### 20.3 证据链（逐条实际读取）

| # | 文件:行号 | 证据 |
|---|---|---|
| 1 | `lib/pages/reader/reading_logic.dart:572-573` | 注释原文：`///当前的章节位置, 从1开始` → `int order;` |
| 2 | `lib/pages/reader/comic_reading_page.dart:295-311` | 首页 `if (logic.order == 1 && logic.index == 1) { h.ep = 0; h.page = 0; }`；否则 `h.ep = logic.order; h.page = logic.index;` |
| 3 | `lib/pages/reader/comic_reading_page.dart:804,820` | `var indexes = <int>[logic.index - 1];`、`final first = ... logic.index - 1` → **数组下标**才是 0-based，`logic.index` 是 1-based |
| 4 | `lib/foundation/history_open_mode.dart:83-88` | `var page = item.page > 0 ? item.page : 1;`、`var ep = item.ep > 0 ? item.ep : 1;` → 0 被收敛为 1，说明 0 是特殊值 |
| 5 | `lib/foundation/history_open_mode.dart:104` | `if (downloaded.contains(ep - 1))` → `ep` 1-based、`downloadedEps` 0-based，两者差 1 是**内部索引**差异 |
| 6 | `venera/lib/foundation/history.dart:55-59` | venera 注释明确 `ep`/`page` 为 1-based |
| 7 | `venera/lib/utils/data.dart:225-226` | venera 自己的 Pica 导入：`int ep = comic["ep"] == 0 ? 1 : comic["ep"]` → 证明 venera 口径是「0 视为 1，其余原样」 |

### 20.4 错误根因（供后续防再犯）

**症状**：把 `lib/foundation/online_download_manager.dart:276` 的注释「All indexes stay zero based」当成了 `history` 表的存储语义。

**实际情况**：那条注释描述的是**下载器内部的章节/页索引**（`downloadedEps`、`chapterPageCounts` 等内部数组），与 `history` 表的 `ep`/`page` 字段**不是同一套坐标**。二者相差 1 是正常的，但**不能反过来推出 history 是 0-based**。

**判据**：判断某个字段的基准，要看**写入它的代码**，不要看下游消费方的数组下标。

### 20.5 影响面

- 本文档 §4.2 / §4.3 已按正确结论改写；
- 影响 §16（标题桥接）中对页码的引用：`image_favorites` 定位文件时，venera 的 `page`（1-based）对应页图文件名 `page - 1`（因为**文件名是 0-based**）；这是**文件名**与**字段**的差，不是两库字段基准的差；
- 已通过消息通知正在写 69 号计划的子代理；
- **执行 69 号计划时必须以此节为准**，计划文档里若出现 `-1`/`+1` 的字段换算，视为 must-fix。

---

## 21. 用户设计（2026-12-05 晚）：导入指引 + 暂存区设计

> 本节记录用户对「导入指引」与「已下载落点」的完整设计，是新计划的事实依据。**尚未实现**，仅固化需求。

### 21.1 核心概念：原路径暂存，新目录为最终归宿

| 概念 | 是什么 | 用途 |
|---|---|---|
| **原路径** | venera 的下载目录（用户要导入的那个） | **暂存区**：导入时在此生成一份 `download.db`，承载「覆盖」与「未覆盖」两类数据；文件原地不动 |
| **本应用下载目录** | 用户新选的一个路径（**不是**原路径） | **最终归宿**：匹配完成后，条目逐条移入这里，才正式在「已下载」页带完整标签 |

**为什么这样设计**（用户原意）：
- 不打算直接使用 venera 的下载目录作为本仓下载根；
- 匹配之前，覆盖的（有源 id 但缺标签）和未覆盖的都留在原路径；
- 「先不一个个的迁移」，等匹配功能做好、元数据补齐后，再逐条移动进本应用下载目录。

### 21.2 引导流程（整页分步，用户已选形态）

```text
1. 欢迎页
2. 选择数据包（.venera 文件）
3. 选择导入模式：
   ├─ A. 仅导入数据 → 执行包导入（69 号能力）→ 完成
   └─ B. 连同下载目录 → 走第 4 步
4. （仅 B）选择 venera 下载目录（原路径）
5. （仅 B）选择本应用下载目录（新路径，最终归宿）
6. 执行导入：
   a. 包内数据（收藏/历史/图片收藏/Cookie/账号）—— 69 号能力
   b. 在【原路径】生成 download.db，扫描作品目录登记
   c. L1/L2 源恢复（local.db 可选 / 标题桥接）→ 标记「覆盖」/「未覆盖」
7. 结果页：已导入 N 条、已覆盖 M 条、未覆盖 K 条
```

- 形态：**整页分步引导**（同首次引导风格）
- 可重看：入口常驻，**不做「已看过」标记**（逻辑最简单）
- 入口：设置 → 数据管理 → 用户数据导入/导出 区块内新增一个入口

### 21.3 覆盖 / 未覆盖的落点

| 类别 | 定义 | 显示位置 | 来源字段 |
|---|---|---|---|
| **覆盖** | 能匹配到源（有 `sourceKey` + 作品 id），但**缺标签** | 「已下载」页可见 | 来源带后缀 **`[源]-缺`**，如 `JM-缺` |
| **未覆盖** | 匹配不到源（只有目录名/文件，无 id） | **只在**「工具页 → venera 导入管理」内可见 | 无源 |

### 21.4 「venera 导入管理」（工具页新增）

- 位置：工具页（`lib/pages/tools.dart`）
- 结构：**两个胶囊挡位切换**：「覆盖」/「未覆盖」
- 另有**匹配队列页面**：**本次只留入口，暂不实现**（用户后续自行实现与接入）
- 匹配完成后：条目转入本应用已下载，**不再在该管理页显示**

### 21.5 与既有计划的关系

| 计划 | 覆盖 | 本设计的依赖 |
|---|---|---|
| 69 号（待执行） | 仅包内数据 | 引导的 A 分支依赖它 |
| **本设计（新计划）** | 引导 UI ＋ B 分支（原路径 download.db 生成 ＋ L1/L2 恢复 ＋ 覆盖/未覆盖标记）＋ 工具页管理页 ＋ 已下载来源后缀 | 依赖 69 号先落地 |
| 后续（未立） | 匹配功能 ＋ 逐条移入本应用下载目录 | 本设计为它准备数据与入口 |