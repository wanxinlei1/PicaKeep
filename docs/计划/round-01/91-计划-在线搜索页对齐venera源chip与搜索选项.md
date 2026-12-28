# 91-计划-在线搜索页对齐venera源chip与搜索选项

- 状态：**代码与自动化已完成（2026-12-09），多组选项已落地（见 §9），真机观感待验**
- 类型：计划（对齐 venera 在线搜索页）
- 涵盖：在线搜索页的**源选择 chip 样式**、**源显示名去「自定-」前缀**、**JS 源 `search.optionList` 搜索选项接入**、**页面上下间距收紧**、**「目标」行新增设置按钮**、**多组搜索选项（分类 / 最少星星 / 语言 / 排序）落地与持久化**。**不含**：搜索页布局的其它重构（输入框 / 结果页 / 历史与收藏区形态）。
- 创建时间：2026-12-09
- 关联计划：`77-计划-JS源页面与接入点.md`（JS 源注册表与运行时，本计划只在其上补 `searchOptions` 元信息）、`88-计划-JS源真实兼容度与API补全.md`（真实源兼容度口径）
- 编号说明：round-01 内已用到 90，本计划取 91

---

## 1. 问题

用户在真机上把自定源与 venera 并排对比后提出 5 条：

| # | 现象 | 定位 |
|---|---|---|
| 1 | 我们的源 chip 比 venera 更高更宽、圆角更大 | `online_search_page.dart` 用的是 Material `ChoiceChip`；venera 用自绘 `OptionChip`（`horizontal:16/vertical:6`、圆角 8、`Border.all(outline)`、默认字号） |
| 2 | 源名显示成「自定-包子漫画」 | `comic_source.dart:553` 写死 `'自定-${name}'` |
| 3 | 自定源没有「排序」这类选项，venera 有 | `comic_source.dart:573` 写死 `searchOptions: const []`，注释说「P0 不声明选项」 |
| 4 | 搜索框与「目标」之间、各区块之间留白过大 | `ListView` 的 `padding: fromLTRB(20, 8, 20, 104)` + 各处 `SizedBox(height: 16/24)` |
| 5 | 「账号」旁没有 venera 那个齿轮 | venera 是 `manageSearchSources`（管理哪些源出现在搜索目标列表里），我们完全没有对应入口 |

## 2. 方案

### 2.1 新增 venera 形态的 `OptionChip`（`lib/components/option_chip.dart`）

照 venera `lib/components/select.dart:255` 的 `OptionChip` 实现：

- `AnimatedContainer(duration: 200ms)` + `BoxDecoration`：
  选中 `secondaryContainer` 底色 + `secondaryContainer` 边框，未选中 `surface` 底色 + `outline` 边框；
- `BorderRadius.circular(8)`（**不是** Material chip 的胶囊形）；
- `Material(color: transparent)` + `InkWell` + `Padding(horizontal: 16, vertical: 6)`；
- 文字走默认 `bodyMedium`（**不放大**）。

补充两点 venera 没做、但本项目必须要的：

- **最小点击区 48dp**：venera 的 `vertical: 6` 只有约 34dp 高。用 `ConstrainedBox(minHeight: 48)` 把点击区撑到 48，同时**视觉高度不变**（装饰画在 `SizedBox(height: 48)` 上、`Align` 垂直居中，chip 本体仍是 34dp 高）。否则无障碍扫描会报「点击区过小」。
- **语义**：`Semantics(button: true, selected: isSelected)`，保留可读性（Material `ChoiceChip` 自带，自绘组件必须显式给）。

### 2.2 源 chip 与搜索选项 chip 全部换成 `OptionChip`

- `online_search_page.dart` 的源选择 `Wrap`；
- `search_options_form.dart` 里全部 5 处 `ChoiceChip` + 1 处 `FilterChip`（排序 / 语言 / 分类 / 最低评分）；
- `online_search_result_page.dart` 的 `_SearchOptionPickerDialog`（结果页「搜索选项」弹窗）。

**为什么连 `FilterChip` 也换**：分类与最低评分在 UI 上就是「多选/单选的选项组」，与排序是同一语义族；用户要求「各源的自定功能」也统一，留着 Material chip 会出现同一个对话框里两种高度。

### 2.3 「自定-」前缀去掉 + 撞名方案

**方案：C（只在真正撞名时加 `(JS)` 后缀），不采用 A/B。**

- **A（一律加后缀）** 等价于把前缀从前面搬到后面，「包子漫画(JS)」仍然不是源声明的名字，用户要的「去除掉」没达成；
- **B（不处理）** 会让搜索页出现两个一模一样的 chip（venera 备份里 `jm`/`ehentai`/`nhentai`/`picacg`/`Komiic` 与内置源**全部重名**），用户点哪个都分不清；
- **C**：只有当某个 JS 源的 `name` 与**其它源**（内置源或另一个 JS 源）重名时，才给该 JS 源加 `(JS)` 后缀。实测 30 个有效源里只有 5 个会撞名，其余 25 个直接显示原名。

实现放在纯函数 `resolveCustomSourceDisplayName(...)`（`comic_source.dart` 顶层），输入「源自己声明的名字 + 其它源的名字集合」，输出显示名；**只比较名字、不改 key**，所以存储、账号、收藏的键全部不受影响。

⚠️ 已知限制：内置源在 R18 可见性关闭时不在 `listedSources` 里，但**仍然出现在 `sources` 里**，所以撞名判定用全量 `sources` 而不是可见列表——否则「关闭 R18 时自定源叫 jm、打开后又变成 jm(JS)」，同一个源两种名字。

### 2.4 JS 源 `search.optionList` 接入

**声明形态（venera 真实源原文，见 §4）统一是 `search.optionList` 数组，每个元素 `{type, options: ["值-显示文本"], label, default}`。**

- 安装期（`JsSources.install`）把 `search.optionList` 读成可 JSON 序列化的元信息存进 `JsSourceRecord.declaredSearchOptionList`；
- 运行期 `ComicSource` 注册 JS 源时用它填 `SearchPageData.searchOptions` / `defaultOption`；
- **老源兜底**：索引里没有该字段（升级前装的源）→ 第一次进搜索页时**建一次引擎现探**（与账号能力探测同一套「懒探测 + 只缓存观测结果」的做法），探到后只放内存、不写回索引；
- **降级**：探不到 / 源没声明 → `searchOptions` 空 → 不渲染「排序」块（现状），不崩。

**选项值怎么传给源**：venera 的 `search.load(keyword, options, page)` 第二个参数是 **`string[]`**，不是单个字符串。我们现在的 `SearchOption.value` 是 `String`（`SearchQuery.option` 也是 `String`），最小改动是**把选中项编码成 JSON 数组字符串**（`["mr"]`）传给源，源侧 `options[0]` 取到的正是它要的值。理由：

- `SearchQuery.option` / 结果页 / 收藏回放 / 历史 全部是 `String` 契约，改成 `List<String>` 会波及 20+ 处；
- 单值选项（`select` / `dropdown`）的语义本来就是「一个值」，用 JSON 数组字符串表达不丢失信息；
- 多选（`multi-select`，如 ehentai 的分类）本轮**不展开**成多选 UI：它需要「多值 Draft + 提交时合并」的新契约，且内置 ehentai 已有等价的内置过滤器。落到 UI 上按 `select` 渲染（首选项之外的多选值不进 UI），**并在 §8 记为遗留**。

⚠️ 兼容性：现在传给 JS 源的 `option` 是**裸值**（如 `'mr'`）。改成 JSON 数组字符串后，源侧拿到的是 `'["mr"]'`。这**只影响 JS 源**——内置源（picacg/jm/ehentai/nhentai/pixiv/komiic）走各自的 `loadPage`，与本次改动无关。为了让改动可回退，`runtime.search` 保留「选项为空 → 传空串」的旧行为（源侧 `options[0] || 默认` 仍能工作）。

### 2.5 间距收紧

| 位置 | 旧 | 新 | 理由 |
|---|---|---|---|
| `ListView.padding` | `fromLTRB(20, 8, 20, 104)` | `fromLTRB(16, 4, 16, 104)` | venera 水平 16；顶部 8 已含 `_IdNavigationHints` 自身 padding，页面层再加 8 就双倍了 |
| ID 直跳提示上下的 `vertical: 8` | 8 | 4 | 该提示自身已有内容高度，再留 8 会把「目标」推远 |
| 「目标」行 | `Row` + 默认 `TextButton` 高度 | `ListTile(contentPadding: zero, minVerticalPadding: 0)` | venera 用 `ListTile`；`TextButton` 自带 48 高度且上下留 8，视觉上比标题高很多 |
| 源 chip 与选项表单之间 | `SizedBox(height: 16)` | 12 | 视觉跟随 chip 变矮 |
| 选项表单与「历史搜索」之间 | `SizedBox(height: 24)` | 16 | 同上 |
| 「历史搜索」与「收藏」之间 | `SizedBox(height: 16)` | 12 | 同上 |

### 2.6 「目标」行新增设置按钮

齿轮 → 新页面 **「搜索源管理」**（`lib/pages/online_search/search_sources_settings_page.dart`）：

- 列出所有 `searchPageData != null` 的源（含当前被隐藏的，便于找回）；
- 勾选 = 该源出现在在线搜索页的目标 chip 列表里；
- 存储**复用** `ComicSourceSettings.pageOrder['search']`（一个 `List<String>`，值为源 key，保持顺序）：
  - **为什么复用 `pageOrder` 而不是新开字段**：`pageOrder` 的语义就是「这个分区的条目顺序」，与「关联页面管理」的 explore/category/favorites 三个分区同一套数据结构；新开字段要多一条迁移与一个写入口，收益为零；
  - **为什么空列表 = 全部显示**：`pageOrder` 在老分区里「没配置过」就是空列表，语义是「不过滤」。首次使用时用户什么都没设置，此时必须显示全部源，否则搜索页会瞬间变空。
- 保存走 `ComicSourcePreferences.saveConfig`（全项目唯一写入口），并 `App.notifyDisplaySettingsChanged()` 让搜索页刷新。

**为什么不是复用 `ComicSourcePagesSettingsPage`**：那个页面只管 explore / category / favorites 三个「关联页面」分区（`_section` 下拉），搜索源是第四类，硬塞进去会让它的下拉多一项、且它的 `_pages` 取数逻辑对搜索源完全不适用（搜索源不需要 `ExploreBindings` 注册表）。新建一个 40 行的页面比改那个页面更小。

## 3. 验收

- `dart analyze lib` → 0 issue；
- `flutter test` 覆盖：`OptionChip` 渲染（选中/未选中/最小点击区/语义）、`resolveCustomSourceDisplayName` 撞名、`search.optionList` 声明 → `SearchPageData.searchOptions`、搜索源管理页勾选 → `pageOrder['search']`；
- 真机：源 chip 与 venera 并排观感一致、「自定-」消失、自定源出现「排序」、齿轮能勾选源。

---

## 4. 真实源的 `search.optionList` 形态取证（2026-12-09）

扫了 `build/venera_backup/comic_source/` 全部 38 个 `.js`：**25 个声明了 `optionList`**（另有 2 个损坏的 `nhentai`、1 个空壳 `kavita`、1 个 `kavita(0)` 0 字节）。形态**统一**为 `search.optionList` 数组，每个元素 `{type, options: ["值-文本"], label, default}`。

| 源 | 原文（节选） | 关键点 |
|---|---|---|
| `jm.js:661` | `{ type: "select", options: ["mr-最新", "mv-總排行", "mv_m-月排行", "mv_w-周排行", "mv_t-日排行", "mp-最多圖片", "tf-最多喜歡"], label: "排序" }` | 单据 select，中文标签 |
| `nhentai.js:273` | `{ options: ["&-Recent", "&sort=popular@today-Popular Today", "&sort=popular-Popular All"], label: "sort" }` | **无 `type`**（缺省 select）；值是查询串 |
| `picacg.js:429` | `{ options: ["dd-New to old", "da-Old to new", "ld-Most likes", "vd-Most nominated"], label: "Sort" }` | label 可缺省（本处有） |
| `hitomi.js:1181` | `{ type: "select", options: ["0-Date Added", "2-Popular:Today", ...], label: "sort", default: null }` | `default: null` |
| `ehentai.js:493` | 三条：`{type:"multi-select", options:["0-Misc",...], label:"Category", default:["0",...,"9"]}`、`{type:"dropdown", options:["-<none>","0-0",...], label:"Min Stars"}`、`{type:"dropdown", options:["-<none>","chinese-Chinese",...], label:"Language"}` | **多条声明** + 多选 + 下拉；`"-<none>"` 的值是空串 |
| `komiic.js:303` | `optionList: []` | 空数组 = 没有选项 |

`type` 只出现过 `select` / `multi-select` / `dropdown` 三种。

## 5. 落地清单（2026-12-09）

### 5.1 新组件 `lib/components/option_chip.dart`

按 venera `select.dart:255` 的几何（圆角 8、`h:16/v:6`、`surface`+`outline` / `secondaryContainer`、默认字号），并补两件 venera 没有的事：

1. **48dp 最小点击区**：装饰画在 48 高的容器上、chip 本体 34 高（视觉与 venera 一致，可点区域达标）。
2. **完整语义**：`Semantics(button, selected, label, focusable, focused, onFocus, onTap)`。`onFocus` 必须显式给——`SemanticsAction.focus` 只在 `onFocus != null` 时挂上，否则 round19 的 `_semanticActivate(focus: true)` 会失败（实测）。

⚠️ **踩过的坑（写在这里防止回归）**：`ConstrainedBox + Align(centerLeft)` 在无界父级下会把 chip 撑成整个屏幕（实测 800×600），点是点不到的。必须用 `Center(widthFactor: 1, heightFactor: 1)`——只撑高度、宽度跟内容。

### 5.2 全部 chip 换 `OptionChip`

`online_search_page.dart`（源 chip + ID 直跳的「打开漫画/作者页」）、`search_options_form.dart`（排序/语言/分类/最低评分，原 5×`ChoiceChip` + 1×`FilterChip`）、`online_search_result_page.dart`（结果页「搜索选项」弹窗）。

### 5.3 「自定-」前缀：改成「撞名才加 `(JS)`」

`resolveCustomSourceDisplayName(declaredName, takenNames:)`：

- 不撞名 → 直接显示源声明名（25 个源里 20 个走这条）；
- 撞名 → `名字(JS)`（5 个：禁漫天堂 / ehentai / nhentai / Picacg / Komiic）。

判重用**全量 `ComicSource.sources`** 而不是 `listedSources`：内置源随 R18 开关进出可见列表，用可见列表判重会让同一个源在开关切换后改名。

### 5.4 JS 源搜索选项

链路：`JsSources.install` → `_readSearchOptions(host)`（读 `__jsSource.search.optionList`，只读数据、不读函数）→ `JsSourceRecord.declaredSearchOptions` → `ComicSource._jsSearchOptions` → `SearchPageData.searchOptions` / `defaultOption`。

- **老源升级**：`ComicSource.upgradeLegacyJsSearchOptions()`（搜索页 `initState` 里 `unawaited` 触发）。探到后写回索引 + **先移除旧实例**再 `refreshJsSourceRegistrations()` + 通知可用性变化。不移除旧实例的话索引更新了、注册表里还是老对象（实测就是这个坑）。
- **降级**：探不到 / 没声明 → `searchOptions` 空 → 不渲染「排序」块。
- **只取第一条声明**：`SearchQuery.option` 是单值；多条声明（ehentai.js 的分类+评分+语言）需要多维选项契约，本轮不做（见 §8 遗留）。

### 5.5 `runtime.search` 的 option 实参

venera 的 `search.load(keyword, options, page)` 第二参是 **`string[]`**。本仓 `SearchQuery.option` 是 `String`，所以 `encodeSearchOptionArgument('mr') → '["mr"]'`，空选项 → 空串（与改动前一致）。解码函数兼容旧格式裸值，历史 / 收藏回放不受影响。内置源走各自的 `loadPage`，不受影响。

### 5.6 间距

| 位置 | 旧 | 新 |
|---|---|---|
| `ListView.padding` | `fromLTRB(20, 8, 20, 104)` | `fromLTRB(16, 4, 16, 104)` |
| ID 直跳提示上下 | `vertical: 8` | `vertical: 4` |
| 「目标」行 | `Row` + `TextButton.icon` | `ListTile(contentPadding: zero, visualDensity: compact)` |
| chip → 选项表单 | `SizedBox(16)` | `SizedBox(4)`（chip 自身有 48 高度） |
| 选项表单 → 历史 | `SizedBox(24)` | `SizedBox(4)` + 区块标题 ListTile |
| 历史 → 收藏 | `SizedBox(16)` | `SizedBox(8)` |
| 区块标题行 | `Row` + `TextButton` | `_SectionHeader`（ListTile compact） |

### 5.7 设置按钮

「目标」行 `trailing` = 齿轮 + 账号两个 `IconButton`（齿轮 `ValueKey('online-search-sources-settings')`）。齿轮打开**新页面** `SearchSourcesSettingsPage`：

- 勾选 = 该源出现在目标 chip 列表；
- 存储复用 `ComicSourceSettings.pageOrder['search']`（与 explore/category/favorites 同一套结构、同一个写入口）；
- **空列表 = 全部显示**（`resolveSelectedSearchSourceKeys`）；配置里残留的已卸载源不会复活；最后一个源不能被取消（至少保留一个）。
- 不复用 `ComicSourcePagesSettingsPage`：那个页面依赖 `ExploreBindings` 注册表，与搜索源取数完全无关。

## 6. 验收结果（2026-12-09）

- `dart analyze lib` → **No issues found!**
- 新测试：`test/option_chip_and_source_naming_test.dart`（28 例）、`test/online_search_option_list_pipeline_test.dart`（14 例）全绿。
- 改写的既有测试：`round19_search_accessibility_workflow_test.dart`（30 例全绿，`ChoiceChip`/`FilterChip` → `OptionChip`）、`r18_source_visibility_pages_test.dart`（6 例全绿）、`online_search_result_page_test.dart`（80 例，79 过）。
- 合并跑：88 例全绿。
- **既有失败（与本计划无关，改动前同样失败，已用 `git stash` 逐文件复验）**：
  - `online_search_result_page_test.dart` 的「详情准备期间可继续多选」——批量下载准备链路，不涉及 chip；
  - `declarative_complete_ui_workflow_test.dart` 3 例——Windows 临时目录删除锁（`PathAccessException: 另一个程序正在使用此文件`）。
- **真机未验**（本会话无设备）：需在 K30 系列上看 chip 与 venera 的并排观感、自定源排序选项是否出现、齿轮勾选后目标列表即时变化。

## 7. 遗留

1. **多值搜索选项（`multi-select` / 多条 `optionList`）未做**。要做需要把 `SearchQuery.option` 从 `String` 改成「每维一个值」，波及结果页、收藏回放、历史重放、详情页直跳等 20+ 处调用点。当前 `ehentai.js` 的三条声明只取第一条，而内置 ehentai 自带的分类/评分/语言过滤器已经等价覆盖了它的语义。
2. **真机观感**（见 §6）。
3. 老源升级会在首次进搜索页时逐个建引擎；30 个源都装的情况下首次进页会有一次性开销（不阻塞首帧，但后台会忙一阵）。若以后实测有感知，可改成「只升级当前选中源 + 一个空闲时批量」。

## 8. 相关文件

- 新增：`lib/components/option_chip.dart`、`lib/comic_source/js_source/search_option_list.dart`、`lib/pages/online_search/search_sources_settings_page.dart`
- 修改：`lib/comic_source/comic_source.dart`（显示名 / searchOptions / 升级）、`lib/comic_source/js_source/{sources,store,runtime_ops}.dart`、`lib/pages/online_search/{online_search_page,online_search_logic,search_options_form,online_search_result_page}.dart`
- 测试：`test/option_chip_and_source_naming_test.dart`、`test/online_search_option_list_pipeline_test.dart`、`test/round19_search_accessibility_workflow_test.dart`、`test/r18_source_visibility_pages_test.dart`、`test/online_search_result_page_test.dart`

## 9. 多组搜索选项真正落地（2026-12-09 续）

本章取代 §7 第 1 条「多值搜索选项未做」——该遗留已在本轮补完。

### 9.1 问题：选项组永远为空（三处断链）

§5 只做了「解析 `optionList` → `SearchOptionGroup`」这一段，数据没能到达 UI。实测断在三处：

| # | 断点 | 现象 |
|---|---|---|
| 1 | 装源时不采集 `search.optionList` | 索引里 `searchOptions` 永远不存在 |
| 2 | `upgradeLegacyJsSearchOptions` **定义的函数从未被任何地方调用** | 老源补数据路径形同虚设 |
| 3 | `probeJsOptionGroups` 只被上面那个没人调的函数调用 | 运行期探测也不发生 |

结果：`jsOptionGroupsOf()` 恒返回空列表，搜索页一组选项都不渲染——用户看到的就是「venera 有分类 / 最少星星 / 语言 / 排序，我们只有一个标题写死『排序』的空块」。

### 9.2 方案：索引持久化 + 按需探测

- **持久化**：`JsSourceRecord.declaredSearchOptions`（`store.dart`）。`toJson` 里**空数组不写**——几十个源的索引里全是 `"searchOptions": []` 只是噪声。解析坏条目单独丢弃，不让一条声明毁掉整个索引。
- **取数优先级**（`ComicSource.jsOptionGroupsOf`）：**索引声明 → 运行期探测缓存 → 空**。索引优先是关键：搜索页每次进入都会调它，绝不能在首帧建引擎。
- **按需探测**（`online_search_page.dart` 的 `_ensureJsSearchOptions`）：用户**选中**某个 `custom_js_*` 源时才探那一个。`flutter_qjs` 引擎建在 UI isolate，25+ 个源批量初始化会卡住界面数秒；用户通常只用少数几个源。
- **探测即写回**：`probeJsOptionGroups` 探到结果后顺手 `JsSources.recordSearchOptions(...)` 落盘，下次冷启动首帧直读。写失败只记 warning（内存结果仍可用，下次再补）。
- **全量预热保留但不自动跑**：`upgradeLegacyJsSearchOptions` 供将来「刷新源信息」这类显式操作调用，**不放在 app 启动路径**（原因同上：UI isolate 连建 25 个引擎会卡数秒）。

### 9.3 单值兼容层

`SearchPageData.searchOptions` + `defaultOption` 是内置源的老契约（一排互斥选项 + 一个默认值），而 JS 源的多组走 `optionGroups`。仍有老入口只认单值（历史回放、收藏的搜索词），所以 `ComicSource.jsSingleOptionViewOf` 从**第一组**派生一份：

- 只有一组 → 选项全转过去，默认值取该组 `effectiveDefault`；
- 多组 → 选项转第一组的，**默认值留空**（多组默认值压不成一个字符串，硬塞第一条会让源按位置消费时查错分类）。

### 9.4 页面形态（venera 对齐）

| 项 | 改动 |
|---|---|
| 目标源 chip | `ChoiceChip` → `OptionChip`（圆角 8 / 内边距 16-6 / 默认字号 / 48dp 点击区） |
| 齿轮入口 | 「账号」右侧新增 `IconButton(Icons.settings_outlined)` → `SearchSourcesSettingsPage`（对应 venera `buildSearchTarget` 的 `trailing`） |
| 上下边距 | `fromLTRB(20, 8, ...)` → `fromLTRB(16, 4, ...)`；源 chip 与选项块间距 16 → 12 |
| 源显示名 | 去掉「自定-」前缀；**仅真撞名时**追加 `(JS)`（`resolveCustomSourceDisplayName`，区分大小写——`Picacg` 与 `picacg` 视觉可区分，不硬加后缀）；空名原样返回 |
| 三种 type | `select` → 单选 chip 行；`multi-select` → 可反复开关的 chip；`dropdown` → 下拉（`_JsDropdownGroup`） |
| 组标题 | 用源自己声明的 `label`，没写才回落「选项」——**不再回落成「排序」**（ehentai.js 第一组是 Category） |

### 9.5 验收

- `dart analyze lib` → **No issues found!**
- `flutter test`（本主题直接相关）：
  - `option_chip_and_source_naming_test.dart` 28 例 + `online_search_option_list_pipeline_test.dart` 14 例 + `online_search_multi_group_form_test.dart` 6 例 + `r18_source_visibility_pages_test.dart` 6 例 → **合并 54 例全绿**；
  - `round19_search_accessibility_workflow_test.dart` → **30 例全绿**（8 种 phone 组合 × 生产工作流 + 2 条快速切源）；
  - `online_search_result_page_test.dart` → **80 例，79 过 1 失败**；失败那条「详情准备期间可继续多选」是**改动前就存在**的批量下载准备链路问题（§6 已记录），不涉及 chip。
- 覆盖点：索引 `searchOptions` 往返序列化、**空数组不写索引**、老源升级写回、已登记的源不重复探测、源什么都没声明时保持空、`pageOrder['search']` 的勾选 / 取消勾选 / 最后一源不可取消 / 全部显示、`resolveCustomSourceDisplayName` 五种命名场景、`SearchOptionsForm` **多组渲染**（4 组标题一个不少、label `Category` 时不出现「排序」、`select`/`multi-select`/`dropdown` 三种形态、空 label 回落「选项」）。

### 9.6 测试文件的 chip 类型同步（2026-12-09）

`r18_source_visibility_pages_test.dart`、`round19_search_accessibility_workflow_test.dart`、
`online_search_result_page_test.dart` 三个既有测试当时按 `ChoiceChip` / `FilterChip` 断言；
实现侧把搜索页与搜索选项表单统一成 `OptionChip` 后它们会「找不到控件」。

同步口径：**只替换确实由搜索页 / 搜索选项表单渲染的 chip**。
`round19` 的 `AlertDialog`（结果页「搜索选项」弹窗）内部同样复用
`SearchOptionsForm`，所以也要替换；而结果页里**其它** `ChoiceChip`
（`online_search_result_page.dart:1904`，不属本主题）保持不动。

### 9.7 已知限制

- `multi-select` 的真值以 JSON 数组字符串提交给源（`'["0","1"]'`），与 venera `encodeSearchOptionArgument` 同口径；**单值老入口只能回放其中一个值**（见 §9.3）。
- 探测失败会缓存「空结果」到本次会话结束（不重试），下次冷启动会再试——这是有意取舍：避免搜索页每次重建都去撞同一个失败的源。

## 10. 搜索源排序（2026-12-11 追加）

**问题**：搜索源管理页只能勾选 / 取消勾选，**不能调整顺序**。`ComicSourceSettings.pageOrder['search']` 本身就是有序列表（`searchableSources` 按它排序），但页面上没有任何入口能改这个顺序——用户想让自己常用的源排在目标列表前面时无路可走。用户要求：加排序功能，用**长按排序图标**的方式，图标放在勾选框左边（截图橙框位置）。

**方案**：

- 列表从 `CheckboxListTile` 换成 `ListTile` + `trailing: Row[拖拽手柄图标, Checkbox]`，手柄是 `Icons.drag_handle`，**位置在勾选框左边**（用户截图橙框处）。**起拖热区是整个条目**：`ReorderableDelayedDragStartListener` 包整行（长按条目任意处即可拖动），手柄图标只是视觉提示、不单独接手势。`ReorderableListView.builder` + `buildDefaultDragHandles: false`。
- **每一行都能拖**（`enabled: !_saving`），不分勾没勾选——顺序与勾选是**两件独立的事**，用户可能想先把位置排好再决定勾不勾。
- 顺序算法**复用** `foundation/template_field_order.dart` 的 `reorderTemplateFieldOrder`（27 号 / 32 号主题已经用同一份，`onReorder` 的「移除前索引」语义坑只在一个地方守着）。
- 拖动后**先本地生效再落盘**：`_draggedOrder` 暂存新顺序并立即 `setState`，`saveConfig` 完成后清空、顺序回到 config。否则保存期间那次 rebuild 会把列表闪回旧顺序。

### 10.1 关键修正：顺序与勾选必须分开存（2026-12-11 用户反馈）

**第一版做错了**：把 `pageOrder['search']` 当**白名单**（在列表里 = 勾选），渲染成「已选在前、未选在后」两段。用户实际使用时发现：**取消勾选后这一项立刻跳到下半区去了**，而他的心智是「只是不显示，位置还在那儿，重新勾上应该回到原位」。

于是改成与「关联页面管理」三个分区**同一套结构**：

| 语义 | 存储 | 缺省 |
|---|---|---|
| 源的先后 | `pageOrder['search']`（全部候选源的 key，**与勾不勾选无关**） | 注册顺序 |
| 是否显示 | `pageVisibility['search/<key>']`（`false` = 不勾选） | `true`（全部显示） |

- 页面单列一序：`pageOrder` 里的 key + 不在其中的按注册顺序追加，**不再分已选/未选两段**。
- 取消勾选只翻一个 bool，`pageOrder` 一字不改 → 位置不动、重新勾上回原位。
- `searchableSources` 改为 `listedSources` ∩ 声明了搜索能力 ∩ `isPageVisible('search', key)`，再按 `pageOrder` 排序。
- 「全部显示」按钮改为**清掉 `pageVisibility` 的 `search/` 前缀项**（= 全部勾选），**保留 `pageOrder`**——用户点它想显示全部，不是想重置排好的顺序。
- 删除了 `resolveSelectedSearchSourceKeys`（白名单语义的纯函数，不再需要）；它原来的 3 条用例改由 `online_search_option_list_pipeline_test.dart` 的「顺序与勾选分离」组覆盖。

**验收**：

- `dart analyze lib` → **No issues found!**
- `test/search_sources_sort_test.dart` **7 例**（全部真实长按拖动，非降级断言）：
  1. 每一行都有 `Icons.drag_handle`、listener `enabled == true`、`index` 与行位置一致；
  2. **取消勾选：手柄仍在、行序完全不变、`pageOrder` 不被改写**，只翻 `pageVisibility`；
  3. **重新勾上回到原位**（不是追加到末尾）；
  4. 长按把第 1 行拖到末位 → `pageOrder['search']` 落盘为 `['beta','gamma','alpha']`，列表 UI 同步；
  5. 拖动只改顺序、不改变勾选集合；
  6. **未勾选的源也能拖**：把未勾选的 beta 拖到末位 → `pageOrder` 变、beta 仍不勾选、`searchableSources` 仍不含它；
  7. 搜索页 `searchableSources` 顺序与管理页顺序逐项一致。
- `test/online_search_option_list_pipeline_test.dart` 的「顺序与勾选分离」组 **8 例**：默认全部可见、取消勾选不改写 `pageOrder`、重新勾上回原位、按 `pageOrder` 排、残留已卸载源被忽略、点条目取消只翻可见性、取消后条目仍在原位、最后一源不可取消、「全部显示」清可见性但保留顺序。
- 合并跑本主题相关测试：`option_chip_and_source_naming` 25 + `online_search_option_list_pipeline` 18 + `online_search_multi_group_form` 6 + `r18_source_visibility_pages` 6 + `search_sources_sort` 7 = **62 例全绿**；`round19_search_accessibility_workflow` **30 例全绿**。

**测试里记下的控件语义坑**：`ReorderableListView` 要求被拖项**顶端越过最后条目底边**才会把 `newIndex` 落到 `itemCount`，所以「拖到第 3 行位置」的实际位移要取 `3.5 × 行高`；按 `2 × 行高` 只会得到相邻交换。这是控件索引语义，不是页面缺陷（helper 里已注释）。
