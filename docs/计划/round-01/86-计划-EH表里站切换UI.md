# 86 · EH 表里站切换 UI（登录页分段按钮 + 账号页切换控件）

状态: 部分完成
类型: 计划

**性质：计划（UI 改造，用户需求 1 + 3）**。按 `AGENTS.md`「编号 = 主题，不是批次」：同主题后续修复/小补充追加章节，不开新编号。
**主代理兜底说明**：本计划由主代理（lead）在两名计划子代理连续失败后依据 85 号调研与独立验证结论撰写；计划审查由独立子代理执行。

涵盖: E-Hentai 登录页顶部「搜索站点」由下拉框改为分段切换按钮（图三「删除行为」样式）；账号管理页 E-Hentai 标题行右侧新增表里站切换控件（图四橙框位置）；两处共用 `settings[20]` 并收敛写路径到 `ComicSourcePreferences.save`；配套翻译键、定向测试与文档同步。
**不含**: igneous 自动获取（见 87 号计划）；登录页 Cookie 表单结构；其他源的账号行；Webview 登录流程；账号页整体重排。

创建时间: 2026-12-07
最后修改时间: 2026-12-07
来源/作者: 主代理兜底（依据 3 份独立调研 + 3 份独立验证，见 85 号）
编号说明: 79-84 号已被并行会话的磁力下载计划占用，本主题顺延取 86/87
关联计划: `85-调研-EH表里站体验现状与方案候选.md`（事实基线）；`87-计划-EH-igneous自动获取.md`（后续同改 `eh_login_page.dart`，**必须等本计划合入后串行执行**）
拆分文档: 87-计划-EH-igneous自动获取.md（新增）

## 0. 结论摘要

1. **两处都换同一个组件**：仓库唯一分段控件是 `lib/components/animated_segmented_control.dart` 的 `AnimatedSegmentedControl<T>`（设置页「删除行为」同款）。**账号页已 import**（`accounts_page.dart:6`）；**登录页需新增**该 import——无需新组件、无需新依赖。
2. **登录页**：`eh_login_page.dart:161-187` 的 `DropdownButtonFormField` 换成「搜索站点」标签 + 限定宽（maxWidth 320）的分段控件，档位「表站 / 里站」。
3. **账号页**：`accounts_page.dart:319-360` 的 EH 标题行右侧加 `SizedBox(width: 96)` 小号分段控件（高 32 / 字号 11），仅 `source.key == 'ehentai'` 且已登录时渲染。
4. **写路径统一**：两处都走 `ComicSourcePreferences.save({20: v}, sourceKey: 'ehentai')`（自动广播 + 清 EH 响应缓存 + 探索/搜索结果刷新），不再用登录页旧的「直接赋值 + `updateSettings`」。
5. **必须归一的坑**：`settings[20]` 语义是「只有显式 `'0'` 是表站，其余含空串都是里站」，而分段控件对未知值静默回退首档 ⇒ 传 `selected` 前必须归一化为 `'0'/'1'`，否则 UI 与真实请求站点相反。
6. **写冲突约束**：项目当前有并行会话在开发磁力下载，工作树存在大量未提交改动；执行前必须核对目标文件 clean 与行号一致，发现被改先停下报告。

## 1. 任务目标

- 用户打开「E-Hentai 登录」页：顶部站点选择从下拉框变为分段按钮（表站 / 里站），点击即保存并生效；样式与设置页「删除行为」一致（紫色胶囊滑块）。
- 用户打开「账号管理」页且 EH 已登录：EH 标题行右侧出现同一个表里站切换控件，点击即可切换，无需退出登录或重新登录；切换后该页 cookies 区显示与当前站点一致的值。
- 两处控件状态实时一致（都读 `settings[20]`）；切换后探索页与搜索结果页在返回时按新站点工作。
- 保存失败有明确提示且不留下半更新状态。

## 2. 当前理解的用户意图

用户三项需求中本计划承载第 1、3 项（原话语义见 85 §1）：
- 「吧站点选择改为图三那种切换按钮的样式」——图三 = 设置页「删除行为」右侧的胶囊分段按钮；
- 「可以增加一个表里站切换按钮吗样式参考我想要的那种，图四」——图四橙框 = 账号管理页「E-Hentai + 已登录」标题行右侧空位。

用户的动机（由 85 的入口排查补全）：已登录后账号页正常 UI 没有登录页入口，想在表站与里站之间换，只能退出重登；新增控件后应直接切换、不动 cookie。

## 3. 事实基线（2026-12-07 实测，详见 85 §2）

| 事实 | 位置 |
| --- | --- |
| 登录页布局：内容宽 = min(460, 屏宽−40)；320dp 屏内容宽 280 | `eh_login_page.dart:150-159` |
| 登录页站点下拉：`DropdownButtonFormField`，`key: ValueKey(settings[20])`，`initialValue` 归一化，`logging` 禁用，乐观写 + 回滚 | `eh_login_page.dart:161-187` |
| 登录页其余表单（4 个 TextField、快速填写、登录/FilledButton、Webview 登录、注册）不动 | `:194-261` |
| 分段组件参数：`height=34/fontSize=12/outerRadius=11/innerRadius=8/padding=3`；无 intrinsic width；未知 selected 静默回退首档 | `animated_segmented_control.dart:38-122`、`:79`、`:136-142` |
| `settings[20]` 语义唯一来源：`'0'`=表站，其余=里站 | `eh_site.dart:46-64` |
| 账号页 EH 标题行：`Padding(16,16,16,4)` → `Row` = `Flexible(Text 20sp ellipsis)` + 已登录 badge（内联 `Container`，primaryContainer/圆角 10/11sp）；右侧无控件 | `accounts_page.dart:317-360`（badge :332-347） |
| `_AccountSourceTile` 是所有源共用的通用组件，无按源分支 | `accounts_page.dart:119-120`、`:305-448` |
| 账号页顶部已有分段控件「本地/NAS」（`AnimatedSegmentedControl<AccountStorageMode>`，高 34/字号 12，铺满宽度） | `accounts_page.dart:99-116` |
| 账号页宽屏容器 maxWidth 500 | `account_page_route.dart:142`、`:177-192` |
| 「登录」行仅未登录时出现；已登录正常路径无登录页入口（错误态仍有「去登录」） | `accounts_page.dart:369-373`；`eh_subscription_page.dart:224-228`；`base_online_comic_page.dart:533-544` |
| 保存与刷新链路：`save` → `contentChanged` 含 20 → `notifyAvailabilityChanged('ehentai')` → 清 EH 响应缓存 → `ExploreBindings.refreshContext()` → `notifyDisplaySettingsChanged()`；失败抛 `SettingsCommitException` | `comic_source_preferences.dart:34-62`、`:22-29`；`settings_commit_coordinator.dart:408-456` |
| 探索页监听见 `explore_page.dart:112`、身份含 20 见 `:236-243`；搜索结果页身份含 20 见 `online_search_result_page.dart:307-315`，监听见 `:347`、`:441-468` | 同左 |
| `EhCookieManagementView._values` 是 `late` 字段，仅在 State 构造时按当前站点读一次 | `eh_cookie_management_view.dart:124`、`:128-138` |
| 登录页测试：`test/eh_site_entry_test.dart` 共 76 行，`testWidgets` 在 :57-75，`find.byType(DropdownButtonFormField<String>)` 在 :63-64 | 同左 |
| 8 处 pump `EhLoginPage` 的测试（`test/account_webview_login_page_test.dart` 全文件 :114/:159/:195/:269/:295/:325/:434/:467）依赖 `TextField.at(0/1)`、`FilledButton('登录')`，本计划不增删这两类控件则不受影响 | 同左 |
| 翻译文件顶层只有 `zh_TW` 与 `en_US` 两段（无 `en` 段）；现有复合键「E-Hentai（表站）」在 `:109`/`:783`，「ExHentai（里站）」在 `:110`/`:784`；无「表站」「里站」独立键。`lib/tools/translations.dart:30-36` 把 `settings[50] == 'en'` 映射到 `en_US` 段读取，故新键必须写进 `en_US` | `assets/translation.json`；`lib/tools/translations.dart:30-36` |
| 账号页测试模板（App.init / PathProvider harness）。**注意 :1-84 不含 sqlite 原生库 override、不含 SharedPreferences mock、不调 `ComicSource.init()`** | `test/accounts_page_test.dart:1-84` |
| 登录页测试模板（PathProvider + sqlite override + `App.init` + `SharedPreferences.setMockInitialValues`） | `test/eh_site_entry_test.dart:14-37` |
| 保存链路测试模板（dio 替身避免真实网络） | `test/comic_source_preferences_request_test.dart` |
| `ComicSource.require('ehentai')` 依赖 `ComicSource.sources` 已初始化：`App.init` **不**注册内置源，`ComicSource.init()` 只在 `main.dart:209` 与 `comic_source_preferences.dart:307` 调用；未初始化时抛 `StateError('ComicSource not found: ehentai')` | `comic_source.dart:128-139`、`:311-317` |
| `EhNetwork()` 构造会建 `CookieJarSql`（原生 sqlite），Windows 测试需 `open.overrideFor` 指向 `windows/sqlite3.dll` | `eh_main_network.dart:38-48`、`:77-80`；`test/eh_site_entry_test.dart:25-28` |

## 4. 执行范围（P0/P1/P2）

### P0 —— 登录页分段切换
- 改 `lib/pages/online_comic/eh_login_page.dart`：
  - 新增 import：`package:picakeep/components/animated_segmented_control.dart`、`package:picakeep/foundation/comic_source_preferences.dart`、`package:picakeep/network/eh_network/eh_site.dart`。
  - State 新增 `bool _saving = false;` 与 `Future<void> _onSiteChanged(String value)`（见 §6.2）。
  - 用「标签 + 限定宽分段控件」替换 :161-187 的下拉，其余不动。
- 删除 `ValueKey(settings[20])`（随下拉一起删除）；不要在 `initState` 缓存站点值。

### P0 —— 账号页切换控件
- 改 `lib/pages/accounts/accounts_page.dart`：
  - 补 import：`package:picakeep/base.dart`、`package:picakeep/network/eh_network/eh_site.dart`。**不要**再加 `package:picakeep/foundation/comic_source_preferences.dart`——`accounts_page.dart:1` 已 import，重复加会报 `duplicate_import`；也不要用 `base.dart` 之外的路径取 `appdata`（该文件当前未 import `base.dart`，`appdata` 尚不可用）。
  - `_AccountSourceTileState` 新增 `bool _savingSite = false;` 与 `Future<void> _changeSite(String value)`（见 §6.3）。
  - 在 `Row`（:319-360）已登录 badge 之后、`if (!loggedIn)` 之前插入条件块（见 §6.3）。
- 保存成功后 `setState` 并调用 `_requestInfo()`（刷新 cookies 区）。

### P0 —— 翻译键
- `assets/translation.json`：`zh_TW` 段与 `en_US` 段各补「表站」「里站」两键（值见 §6.1）。文件顶层**没有** `en` 段，不要新建。

### P1 —— 测试
- 改 `test/eh_site_entry_test.dart`：下拉断言 → 分段控件断言；保留原「切站点写 settings[20] 并落盘、`ehBaseUrl` 跟随」的语义；补归一化用例。
- 新增 `test/eh_site_switch_save_failure_test.dart`：布局阻断下保存失败 → SnackBar 且 `settings[20]` 不变。
- 新增 `test/accounts_page_eh_site_switch_test.dart`：EH 行控件存在/尺寸、非 EH 与未登录不出现、切换写入与刷新 cookies 区、320dp + 缩放几何、保存失败提示。
- 回归 `test/account_webview_login_page_test.dart`、`test/accounts_page_test.dart`。

### P2 —— 观感微调（仅在真机/预览确认后）
- 若 EH 标题行因 32 高控件明显比其他源行高，可把 `height` 调 28（组件最小建议 32 来自 19 号计划，28 属越界，需真机观感通过后再定）；默认按 32 执行。

## 5. 不执行的内容

- 不做 igneous 自动获取、刷新按钮、两域合并显示（87 号）。
- 不改登录页 Cookie 表单（字段、顺序、快速填写、Webview 登录、注册）。
- 不改其他源（JM/Picacg/NH/Komiic/Pixiv）的账号行，不给通用 tile 加通用配置项。
- 不改 `settings[20]` 语义（不收紧「只有 '0' 是表站」）、不新增设置槽、不改 settings 布局指纹。
- 不动 `AnimatedSegmentedControl` 组件本身与既有测试。
- 不改账号页顶部「本地/NAS」切换；不重排账号页；不改宽屏容器。
- 不改 Webview 登录时序与 cookie 抓取。

## 6. 具体执行步骤

### 6.1 翻译键（先做，代码依赖键存在）

`assets/translation.json`：
- 顶层只有 `zh_TW` 与 `en_US` 两段（无 `en`），**不要新建 `en` 段**。
- `zh_TW` 段中「E-Hentai（表站）」「ExHentai（里站）」两行之后各补：
  ```json
  "表站": "表站",
  "里站": "裡站",
  ```
- `en_US` 段中同两行之后各补：
  ```json
  "表站": "Public site",
  "里站": "Restricted site",
  ```
- 简中无独立段，源字符串即简中，无需新增（`lib/tools/translations.dart:30-46`：`settings[50]=='en'` → `en_US`，`'tw'` → `zh_TW`，其余直接返回源字符串）。
- 校验：JSON 必须可解析（`python -c "import json;json.load(open('assets/translation.json',encoding='utf-8'))"`；无 python 时用 `pwsh -Command "Get-Content assets/translation.json -Raw | ConvertFrom-Json | Out-Null"`）。禁止手工改坏缩进。

### 6.2 登录页（`lib/pages/online_comic/eh_login_page.dart`）

1) 新增 State 字段与方法（放在 `_parsePasted` 之后）：
```dart
bool _saving = false;

Future<void> _onSiteChanged(String value) async {
  final normalized = value == '0' ? '0' : '1';
  // 归一化只此一处：settings 是位置寻址数组，越界读不到值，按"非 '0' 即里站"取。
  final settingsValue = appdata.settings.length > 20 ? appdata.settings[20] : '0';
  final current = ehPublicSiteSelected(settingsValue) ? '0' : '1';
  if (normalized == current || _saving) return;
  setState(() => _saving = true);
  try {
    await ComicSourcePreferences.save({20: normalized}, sourceKey: 'ehentai');
    if (mounted) setState(() {}); // 协调器已就地发布 settings[20]，重画选中档
  } catch (_) {
    if (mounted) {
      setState(() {}); // 协调器已撤销本补丁，回到原档位
      _showMessage('站点设置保存失败，请重试'.tl);
    }
  } finally {
    if (mounted) setState(() => _saving = false);
  }
}
```
`ehPublicSiteSelected` 是 `eh_site.dart:64` 的公共口径（`settingsValue == '0'`），必须用它而不是手写 `appdata.settings[20] == '0'`——后者会让 `eh_site.dart` 的 import 变成未使用（`unused_import`）。

2) 用以下代码替换 :161-187 的 `DropdownButtonFormField`。**注意：这四个 widget（`Text` / `SizedBox` / `Align` / `SizedBox`）是整体替换原来那一个 `DropdownButtonFormField<String>` 元素，作为 `Column(children: [...])` 列表里的连续几个 list 元素插入**，不是替换某个单 child 参数，也不要用 `Column` 再包一层：
```dart
Text(
  '搜索站点'.tl,
  style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant),
),
const SizedBox(height: 8),
Align(
  alignment: Alignment.centerLeft,
  child: ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 320),
    child: AnimatedSegmentedControl<String>(
      segments: [
        AnimatedSegment<String>(value: '0', label: '表站'.tl),
        AnimatedSegment<String>(value: '1', label: '里站'.tl),
      ],
      selected: ehPublicSiteSelected(
              appdata.settings.length > 20 ? appdata.settings[20] : '0')
          ? '0'
          : '1',
      onChanged: (logging || _saving) ? null : _onSiteChanged,
    ),
  ),
),
const SizedBox(height: 8),
```
说明：`colorScheme` 变量在 `build` 顶部已有（:149）；`appdata` 已通过 `base.dart` 引入（:2）；`logging` 是既有登录互斥，不要复用 `_saving` 充当登录锁；`onChanged` 类型是 `void Function(String)?`，`_onSiteChanged` 返回 `Future<void>` 可直接赋给 `ValueChanged<String>`（`void` 上下文丢弃返回值），不要写成 `async` 箭头。

3) 保留 `:188-192` 说明文案、`:193` 起 Cookie 表单与后续按钮不动。

### 6.3 账号页（`lib/pages/accounts/accounts_page.dart`）

1) import 区补（`accounts_page.dart:1` **已有** `package:picakeep/foundation/comic_source_preferences.dart`，不要再加）：
```dart
import 'package:picakeep/base.dart';
import 'package:picakeep/network/eh_network/eh_site.dart';
```
2) `_AccountSourceTileState` 新增字段与方法（`_showMessage` 实际位于 `accounts_page.dart:226`，不是 :300）：
```dart
bool _savingSite = false;

Future<void> _changeSite(String value) async {
  final normalized = value == '0' ? '0' : '1';
  // 与登录页同源归一：settings 越界按 '0'（表站）读，再交给 ehPublicSiteSelected。
  final settingsValue = appdata.settings.length > 20 ? appdata.settings[20] : '0';
  final current = ehPublicSiteSelected(settingsValue) ? '0' : '1';
  if (normalized == current || _savingSite) return;
  setState(() => _savingSite = true);
  try {
    await ComicSourcePreferences.save({20: normalized}, sourceKey: 'ehentai');
    if (!mounted) return;
    setState(() {});   // 重画选中档 + 控件禁用状态
    _requestInfo();    // 重建 EhCookieManagementView（_values 是 late 字段）
  } catch (_) {
    if (!mounted) return;
    setState(() {});
    _showMessage('站点设置保存失败，请重试'.tl);
  } finally {
    if (mounted) setState(() => _savingSite = false);
  }
}
```
3) 在 `Row`（:319-360）中，`if (loggedIn) ...[ ... badge ... ]` 之后、`if (!loggedIn) ...[ ... ]` 之前插入（同样是 `Row.children` 列表里的连续 list 元素，不是替换单个 child）：
```dart
if (loggedIn && source.key == 'ehentai') ...[
  const SizedBox(width: 8),
  SizedBox(
    width: 96,
    child: AnimatedSegmentedControl<String>(
      height: 32,
      fontSize: 11,
      segments: [
        AnimatedSegment<String>(value: '0', label: '表站'.tl),
        AnimatedSegment<String>(value: '1', label: '里站'.tl),
      ],
      selected: ehPublicSiteSelected(
              appdata.settings.length > 20 ? appdata.settings[20] : '0')
          ? '0'
          : '1',
      onChanged: (busy || _opening || _savingSite) ? null : _changeSite,
    ),
  ),
],
```
约束：标题保持 `Flexible`；badge **不要**套 `Flexible`（否则被压缩换行）；控件必须显式 `SizedBox(width: 96)`（组件无 intrinsic width）。

### 6.4 测试改造

**A. `test/eh_site_entry_test.dart`（改 :57-75 所在 `testWidgets`）**
- 断言从下拉改为：`find.text('搜索站点')` 仍 `findsOneWidget`；`find.byType(DropdownButtonFormField<String>)` 改 `findsNothing`；`find.byType(AnimatedSegmentedControl<String>)` 为 `findsOneWidget`。
- 切换用「取控件 `onChanged` 在 `tester.runAsync` 内直接调用」（与旧用例 :62-67 同法，避免 tap 后异步落盘的时序 flake）。**注意编译陷阱**：控件 `onChanged` 的静态类型是 `void Function(String)?`，对它直接 `await` 会编译失败（`await` 一个 `void` 表达式）；必须先用 `as dynamic` 擦掉静态类型再调用，才能拿到真实 `Future`。旧用例 `test/eh_site_entry_test.dart:62-67` 即用这一写法：
```dart
final control = tester.widget<AnimatedSegmentedControl<String>>(
  find.byType(AnimatedSegmentedControl<String>));
await tester.runAsync(() async {
  // onChanged 静态类型是 void Function(String)?，as dynamic 才能 await 真实 Future。
  await (control.onChanged as dynamic)('1');
});
await tester.pumpAndSettle();
```
- 断言：`appdata.settings[20] == '1'`；磁盘 settings 文件第 20 项为 `'1'`（沿用旧用例读文件写法）；`Uri.parse(EhNetwork().ehBaseUrl).host == 'exhentai.org'`；再切回 `'0'` 断言 `e-hentai.org`。
- 新增归一化用例：`appdata.settings[20] = ''` → pump → `tester.widget<AnimatedSegmentedControl<String>>(...).selected == '1'`（控件不得显示表站）。
- **不要**再加「tap 里站 → 只断言无异常」的轻量用例：`testWidgets` 的 fake-async 下 tap 触发的 `ComicSourcePreferences.save` 落盘队列不会在 `pump()` 内完成，会留下未完成的设置提交任务污染同一文件后续用例。站点切换一律走上面的 `onChanged` 直调用例。
- 保留原测试文件其它内容与 harness。

**B. 新增 `test/eh_site_switch_save_failure_test.dart`**
harness 照抄 `test/eh_site_entry_test.dart:14-37`（`_Paths` PathProvider 替身 + `open.overrideFor(OperatingSystem.windows, ... windows/sqlite3.dll)` + `App.init(dataPathOverride: ...)` + `SharedPreferences.setMockInitialValues({})` + `tearDownAll` 还原 `PathProviderPlatform`）。**注意** `test/accounts_page_test.dart:1-84` 的 harness 不含 sqlite override 与 SharedPreferences mock，不能直接照抄那份。
```dart
testWidgets('站点保存失败时提示且不改写 settings[20]', (tester) async {
  SettingsCommitCoordinator.debugResetAllPathState();
  addTearDown(SettingsCommitCoordinator.debugResetAllPathState);
  appdata.settings[20] = '0';
  appdata.settingsCommit.blockForLayoutMigration(
    SettingsCommitException('测试：布局阻断', retryable: false));
  await tester.pumpWidget(const MaterialApp(home: EhLoginPage()));
  final control = tester.widget<AnimatedSegmentedControl<String>>(
    find.byType(AnimatedSegmentedControl<String>));
  await tester.runAsync(() async {
    // 同 A 组：onChanged 静态类型是 void Function(String)?，需 as dynamic 才能 await。
    await (control.onChanged as dynamic)('1');
  });
  await tester.pumpAndSettle();
  expect(appdata.settings[20], '0');
  expect(find.text('站点设置保存失败，请重试'), findsOneWidget);
});
```
若 `blockForLayoutMigration` 的调用点或参数与当前代码不一致，以 `test/settings_layout_blocked_gate_test.dart` 既有写法为准（该文件已验证该 API）。

**C. 新增 `test/accounts_page_eh_site_switch_test.dart`**
- harness 照抄 `test/accounts_page_test.dart:1-84`（App.init / PathProvider），**并补齐它没有的下列四项**（否则 `ComicSource.require('ehentai')` 与 `EhNetwork()` 都会当场失败）：
  1. `open.overrideFor(OperatingSystem.windows, () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'))`（照 `test/eh_site_entry_test.dart:25-28`，Windows 下 `CookieJarSql` 需要原生库）；
  2. `SharedPreferences.setMockInitialValues({})`；
  3. `setUpAll` 末尾 `await ComicSource.init();`（照 `test/comic_source_preferences_request_test.dart:66-78`）——`App.init` 不注册内置源，不调 `ComicSource.init()` 时 `ComicSource.require('ehentai')` 抛 `StateError`；
  4. `tearDownAll` 里 `EhNetwork().cookieJar.dispose();`（`EhNetwork()` 是单例，不释放会持有临时目录里的 sqlite 句柄）。
- 前置：`ComicSource.require('ehentai').data['token'] = 'ok';` 让 EH 已登录；如需其他源不显示，清其 token。
- 用例清单（每例都要 `expect(tester.takeException(), isNull)`；凡是驱动 `onChanged` 的用例一律用 A 组同款 `await (control.onChanged as dynamic)('1')`，不要写 `await control.onChanged!(...)`）：
  1. `EH 行出现切换控件且尺寸 96x32`：settings[20]='0' → pump → `findsOneWidget`；`tester.getSize(...) == const Size(96, 32)`；`selected == '0'`。
  2. `非 EH 源不出现`：清 EH token、给 `nhentai` token → pump → `find.byType(AnimatedSegmentedControl<String>)` 为 `findsNothing`。
  3. `未登录不出现`：清所有 token → pump → `findsNothing`。
  4. `切换写入并落盘`：`runAsync` 内 `await (control.onChanged as dynamic)('1');`（静态类型同 A 组）→ `settings[20]=='1'`、磁盘第 20 项 `'1'`、`ehBaseUrl` host 为 `exhentai.org`。
  5. `切换后 cookies 区同步`：向两域 jar 分别写入 `igneous=aaa`（e-hentai）/`igneous=bbb`（exhentai），setting='0' → pump → 展开 `cookies` → 看到 `aaa` → 切到里站 → pump → 看到 `bbb`（证明 `_requestInfo` 重建了 `_values`）。
  6. `320dp + textScaler 1.25 与 2.0 无溢出`：`tester.view.physicalSize = const Size(320, 640)`、`devicePixelRatio = 1`、`addTearDown(tester.view.reset)`；用 `MediaQuery(data: MediaQueryData(size: Size(320,640), textScaler: TextScaler.linear(s)), child: ...)` 包裹 `AccountsPage`；断言控件 `Size(96, 32)`、`takeException()` 为 null；1.25 档额外断言 `find.text('已登录')` 单行（`tester.getSize(find.text('已登录')).height < 22`）。
  7. `保存失败提示`：布局阻断下 `onChanged` → SnackBar「站点设置保存失败，请重试」且 settings 仍 `'0'`（用例末尾 `debugResetAllPathState()`）。
- 若 `AccountsPage` 直接 pump 需要 `showAccountsPage` 的路由上下文，按 `test/accounts_page_test.dart` 既有 pump 方式（该文件已验证可直接 pump）。

**D. 回归**
- `flutter test test/account_webview_login_page_test.dart test/accounts_page_test.dart test/account_entry_consistency_test.dart test/eh_site_test.dart`
- 8 处 pump `EhLoginPage`（全文件 :114/:159/:195/:269/:295/:325/:434/:467）依赖 `TextField.at(0/1)` 与 `FilledButton('登录')`，本计划不增删 TextField/FilledButton，回归通过即证明未破坏。

### 6.5 文档同步
- `docs/计划/round-01/`：本计划执行后按 §11 回写；不新开同主题计划。
- `交接文档.md:1001` 的 §136 同议题条目；PK-06 标签在 `交接文档-精简最新版.md:1234`（第 20 条）：补充「86 号已把搜索站点选择改为分段控件、并在账号页 EH 行新增切换控件；已登录用户可直接切站，不再需要退出重登；真机观感未验」。
- `交接待办.md`：§一「已立档、尚未执行的计划」登记 86/87 两条（带「要做什么/为何未完成/如何验证」三要素）；§三 M04（:65）的「搜索站点选择」验证点改为分段控件；闭环后按规则移出。
- 既有复合翻译键「E-Hentai（表站）」「ExHentai（里站）」（`translation.json:109-110`/`:783-784`）**保留不清理**：它们是登录页下拉的旧标签，本计划只改 UI 形态不改文案来源，是否仍有引用未逐一确认；回写区把两条记录为**已知死键**（后续由专门清理计划统一处理，不在本计划顺手删）。
- 架构文档：`docs/架构/` 无独立 EH 页，本次不新建；若执行中确认账号页行为契约变化，在 `docs/架构/01-设计意图手册.md` 的账号/设置相关段落补一条当前行为（未找到则回写区说明原因）。

## 7. 验收标准（可观测、可复跑）

1. **静态**：`dart analyze lib` 与 `dart analyze test` 两条命令（`dart analyze` 只接受**一个**目录/文件参数，不接受多个路径，故按目录跑）。验收口径：**对比改动前基线——触碰文件不新增 issue**；回写区记录两次 analyze 输出中出现在被触碰文件（`lib/pages/online_comic/eh_login_page.dart`、`lib/pages/accounts/accounts_page.dart`、`assets/translation.json` 及新增测试文件）上的行，没有则写「0 行」。
2. **定向测试全绿**：
   `flutter test test/eh_site_entry_test.dart test/eh_site_switch_save_failure_test.dart test/accounts_page_eh_site_switch_test.dart test/account_webview_login_page_test.dart test/accounts_page_test.dart test/account_entry_consistency_test.dart test/eh_site_test.dart`
   记录真实通过数；失败必须贴原始输出摘要。
3. **几何**：登录页在 320dp 屏（内容宽 280）分段控件宽 280；账号页 EH 行控件 96×32；320dp + textScaler 1.25 / 2.0 均无 overflow exception。
4. **行为**：登录页点击「里站」→ `settings[20]=='1'` 且落盘、`EhNetwork().ehBaseUrl` 为 `https://exhentai.org`；再点「表站」→ 回到 `'0'`/`e-hentai.org`。账号页点击后同样落盘，且 cookies 区随当前站点变化。
5. **失败路径**：布局阻断下点击切换 → 出现「站点设置保存失败，请重试」，`settings[20]` 保持原值，控件显示回原档位。
6. **广播链路**：保存后 `App.displaySettingsVersion` 自增（`ValueNotifier<int>`，可直接 `addListener` 计数）、`EhNetwork` HTML 缓存被清。若要断言 `ComicSource.require('ehentai').onlineGeneration` 增加，**必须**在该用例的 `setUpAll` 里先 `await ComicSource.init()`（`App.init` 不注册内置源；`notifyAvailabilityChanged` 只遍历已注册的 `sources`，未初始化时 `require` 抛 `StateError`、`onlineGeneration` 也永远不变）。两种写法二选一，验证后不保留临时断言。
7. **用户可见工作流**：从账号页切到里站 → 返回探索/搜索结果，请求按里站（`foundation/explore/explore_bindings.dart` 指纹含 20、`online_search_result_page.dart` 身份含 20）；实现层测试至少覆盖「保存后 `EhNetwork().ehBaseUrl` 变化 + 通知触发」，探索/结果页的实际重搜留给真机或页面级手动验证并写入回写区。
8. **无回归**：`test/account_webview_login_page_test.dart` 全绿；`flutter analyze` 无新增。

## 8. 风险或注意事项

1. **归一化**（高）：不要直接传 `settings[20]`。空串/非法值必须归一为 `'1'`，否则 UI 显示表站而网络走里站；测试 C 的归一化用例必须存在。
2. **`_AccountSourceTile` 是通用组件**：控件必须按 `widget.source.key == 'ehentai'` 分支，不能用 `source.name`（测试假源 key 是 `'eh'` 的场景在 `test/accounts_page_test.dart`）。
3. **row 挤压**：badge 不套 Flexible；标题保持 `Flexible` + ellipsis；320dp + 字号 1.25 时英文「Logged in」余量很小，2.0 时标题会省略号（允许）。
4. **`EhCookieManagementView._values` 是 late 字段**：不调 `_requestInfo()` 或换 key，切换后 cookies 区不会更新。
5. **保存失败处理**：协调器会撤销本补丁，但 UI 必须 `setState` 重读；不要保留旧下拉的「手工回滚」逻辑。
6. **不要传错 sourceKey**：`ComicSourcePreferences.save(..., sourceKey: 'ehentai')`；传 null 会让所有源 `onlineGeneration+1`，全部探索/结果页重载。
7. **并行会话写冲突**：工作树当前有磁力下载会话的大量未提交改动。执行第一步必须：
   - `git status --porcelain -- <目标文件列表>` 全部无输出；
   - 抽读计划引用行号与代码一致；
   - 若不一致：先重新定位行号并把差异写进回写区；若目标文件被并行会话修改，**停下报告**，不覆盖。
   - 实际撞车点（已核实）：79-84 号磁力计划写域包含 `lib/network/eh_network/eh_main_network.dart`（80 号）与 `lib/comic_source/comic_source.dart`（JS 源会话 12-07 仍在改）。本计划**不改**这两个文件，但 87 号要改 `eh_main_network.dart`——若执行时发现它们已被改，应等 79-84 合入后 rebase 并重定位行号，而非直接覆盖。
8. **不做 release 构建**；测试只跑 `flutter test` 与 `dart analyze`；不 adb 安装。
9. 真机观感（紫色滑块在黑色主题、32 高控件与 20sp 标题的行高差）未验证，回写状态按「部分完成」处理，除非用户在真机确认。
10. **已知的跨计划中间态（不是缺陷）**：86 单独合入、账号无有效 `igneous` 时，切到里站后列表/详情请求会失败——自动获取能力由 87 号补齐。失败文案沿用既有在线源错误提示（`requestWithUri` 的空正文 / 登录失效分支），不会崩溃、不会写坏 cookie。**真机/预览验收时不要把它判成 86 的缺陷**；87 合入后该现象应由「登录成功即自动获取 igneous」消除。

## 9. 诊断思路与关键结论

详见 85 号调研 §2-§4（含三份独立验证的 must-fix）。本计划采用的决策与理由：
- **选择分段控件而非自定义按钮**：仓库已有唯一分段组件，且设置页同款正是用户参照对象；自造会引入第二套视觉与动效。
- **登录页保留「搜索站点」标签而非整行设置项样式**（否决方案 B）：登录页是表单页，图标 + 副标题的整行样式与下方 Cookie 表单风格不一致；窄屏下整行 trailing 只余约 112dp，长标签会省略。
- **账号页控件只放已登录时**：未登录时 EH 搜索/探索不可用，登录页已有同一设置；避免「没登录却能切站」的误导。
- **写路径收敛到 `ComicSourcePreferences.save`**：一次改动同时拿到广播、缓存清理、探索/结果刷新；旧的 `updateSettings` 路径不广播，造成「登录页改站后探索页不刷新」的旧缺陷。
- **账号页控件宽 96 / 高 32 / 字号 11**：参考 `runtime_service_settings.dart:217-237`（136/160 宽）与 `pixiv_comic_page_v2.dart:741-760`（140 宽）的紧凑先例；2 字中文标签在 96 宽每档 45dp 内可容纳，1.25 缩放仍安全。

## 10. 执行约束

执行 AI 必须遵守：

- 只执行本计划明确列出的范围；如遇到影响结果的不确定点、计划与项目冲突，或涉及破坏性/高风险操作，必须先向用户确认。
- 执行前先将顶部状态改为「执行中」，并更新「最后修改时间」。
- 执行前确认目标文件与计划基线一致（先 `git status --porcelain -- <文件>` 与行号核对）；发现并行会话改动或行号漂移时先停下报告，不覆盖他人改动。
- 执行前提炼本计划的核心目标与产品语义；涉及多模式、多角色、多数据源或多状态分支时，必须明确读取来源、操作目标、保存位置和失败处理。
- 执行时按用户可见的完整工作流验收，不能只改或只测单个接口、组件、按钮。
- 执行完成前按验收标准逐条自查；只完成部分能力时，不得标记为已完成。
- 不得删除、覆盖或重写本计划原文；执行结果只能按「执行者 + 时间」追加到文档末尾的「执行结果回写」区。
- 回写时必须同步更新顶部状态与「最后修改时间」：全部完成为「已完成」，仅部分完成或执行失败为「部分完成」，用户取消或明确不再执行为「已废弃」。
- 回写分事实层与经验层。事实层每次必填：验收/测试流程、实际完成内容、本轮执行边界（覆盖了什么 + 明确未覆盖什么及原因）、过程概述、是否遇到问题、未完成事项、相关文件/结果位置。
- 经验层按触发条件填，本轮真涉及即必填，未涉及标「本轮无」，不得整体省略：架构决策与理由（含被否决方案）、接口/行为契约、根因推理链（遇到问题时）、踩坑与「不要再走的路」、技术约束/铁律（标来源强度）、模块职责演变、残余风险/未验证假设。原因：本计划很可能在版本库之外、随会话易失，这些执行当下才掌握、事后从代码反推不出来的信息若不当场记下，后续更新长期文档时将永久丢失。
- 失败或部分完成后的修复应另开新计划，不修改本计划原文。
- 项目硬约束：本仓库只允许 debug/profile 构建；本地 AI 禁止 release 构建；装机只用 K30 系列且保留用户数据；不得 adb uninstall；settings 是位置寻址数组，新增设置只能追加尾部且受 `kSettingsSlotCount` 布局指纹约束（本次不新增设置槽，只写 20）；不得在计划/提交信息里写轮次与计划编号。

## 11. 执行结果回写

执行 AI 在完成本计划后，必须在此处写回执行结果，且不得删除或覆盖原计划内容。
若计划被多次执行或多轮反馈，每条结果需带「执行者 + 时间」分隔，依次追加，不覆盖既有记录。

【事实层 · 每次必填】
- 验收/测试流程：本次如何验证该计划已达成（执行 AI 给出可观察、可复跑的步骤与结果）
- 实际完成了什么
- 本轮执行边界：明确写出「本轮覆盖了什么」与「本轮明确未覆盖什么及原因」，不允许留空；无边界限制则写「全量覆盖，无刻意排除」
- 大概执行过程
- 是否遇到问题（有/无 + 简述）
- 是否有未完成事项（含暂缓原因）
- 相关文件或结果位置

【经验层 · 按触发条件填，触发即必填，未触发标「本轮无」】
- 架构决策与理由：本轮涉及新增基类/模块拆分/引入新机制/否决某方案时填。每条用「选择 X 而非 Y，原因是 Z」；被否决方案与否决理由一并记录。
- 接口/行为契约：本轮涉及跨组件协议时填。格式「契约描述 | 约束方向（谁必须遵守）| 破坏后的静默失效表现」。
- 根因推理链：上面「是否遇到问题」为「有」时填。
- 踩坑与「不要再走的路」：本轮有试过但失败/放弃的路径，或发现隐性约束时填。
- 技术约束/铁律：本轮归纳出「必须做/禁止做」的强制结论时填。每条标注【来源：踩坑归纳 / 推测待验】。
- 模块职责演变：本轮有文件新增/拆分/合并或函数语义变化时填。
- 残余风险/未验证假设：本轮有「改了但未真机验证」或「依赖某服务端/平台行为的假设」时填。每条「前提P → 若不成立的后果 → 验证方式」。

---

- 跨轮诊断模式（可选）：若本计划跨多轮执行/返工，在回写区顶部先写一段「当前诊断结论 + 已排除的方向」，后续每轮只追加增量，避免重复读全文。
- 后续若有反馈修改，继续在此区按「执行者 + 时间」追加，不新开文件（除非属于新意图或修复计划）。

---

### 执行者：executor-86 · 时间：2026-12-07

【事实层 · 每次必填】

- 验收/测试流程：
  - 定向测试（必须命令）：`flutter test test/eh_site_entry_test.dart test/eh_site_switch_save_failure_test.dart test/accounts_page_eh_site_switch_test.dart test/account_webview_login_page_test.dart test/accounts_page_test.dart test/account_entry_consistency_test.dart test/eh_site_test.dart` → **7 文件 58 项全部通过（exit 0，`+58: All tests passed!`）**。其中单独复跑确认：`eh_site_entry_test.dart` 4/4、`eh_site_switch_save_failure_test.dart` 1/1、`accounts_page_eh_site_switch_test.dart` 7/7。
  - 静态：`dart analyze lib` → **No issues found（0 issue）**；`dart analyze test` → **9 个 info，全部在他人文件**（`eh_torrent_network_test.dart` 3 条、`settings_operation_queue_notification_page_test.dart` 6 条），本计划触碰文件相关行 **0 行**；本计划触碰的 5 个文件（`eh_login_page.dart`、`accounts_page.dart`、3 个测试文件）逐个 `dart analyze <file>` 均 **No issues found**。
  - 几何/行为断言已实测：登录页 320dp 内容宽 280（`tester.getSize` = 280）；账号页 EH 行控件 96×32；320dp + textScaler 1.25 / 2.0 均无 overflow exception 且 badge 在 1.25 下单行（高度 < 22）；保存失败时 SnackBar「站点设置保存失败，请重试」出现且 `settings[20]` 保持 `'0'`；切换后 `settings[20]`、磁盘 settings 第 20 项、`EhNetwork().ehBaseUrl` host 三处一致；保存后 `App.displaySettingsVersion` 自增。
  - 补充：`EhNetwork` HTML 缓存清理未做自动化验证（`_htmlCache` 无公开读取接口），仅断言了广播 `displaySettingsVersion`。
  - 未执行/无法执行：`flutter build` 任何模式、adb 安装（按项目约束禁止）；真机观感、真实站点全流程、探索/结果页实际重搜未验。
- 实际完成了什么：
  - `lib/pages/online_comic/eh_login_page.dart`：删除「搜索站点」`DropdownButtonFormField`（含 `ValueKey(settings[20])`），改为标签 + `ConstrainedBox(maxWidth: 320)` 的 `AnimatedSegmentedControl<String>`（表站/里站）；新增 `_saving` 与 `_onSiteChanged`（归一化后走 `ComicSourcePreferences.save({20: v}, sourceKey: 'ehentai')`，失败 SnackBar、不乐观写）。
  - `lib/pages/accounts/accounts_page.dart`：补 `base.dart` / `eh_site.dart` import；`_AccountSourceTileState` 新增 `_savingSite` 与 `_changeSite`（同一保存路径，成功后 `setState` + `_requestInfo()`）；EH 标题行在已登录 badge 后新增 `SizedBox(width: 96)` 的 32 高 / 11 字号分段控件，条件严格为 `loggedIn && source.key == 'ehentai'`。
  - `assets/translation.json`：`zh_TW` 与 `en_US` 各补「表站」「里站」两键（值分别为 表站/裡站、Public site/Restricted site）；旧复合键保留为已知死键（见下）。
  - 测试：改 `test/eh_site_entry_test.dart`（下拉→分段断言、两站点切换+落盘+ehBaseUrl、归一化、320dp 宽 280、displaySettingsVersion 广播）；新增 `test/eh_site_switch_save_failure_test.dart`（1 例）；新增 `test/accounts_page_eh_site_switch_test.dart`（7 例：控件存在/尺寸、非 EH 不出现、未登录不出现、切换落盘、cookies 区同步、320dp+1.25/2.0、保存失败）。
  - 文档：`交接文档.md` §136 条目与 §10.2 PK-06 待办补充；`交接文档-精简最新版.md` 第 20 条补充；`交接待办.md` §一登记 86/87 两条、§三 M04 改为分段控件说明、顶部最后更新时间更新。
- 本轮执行边界：**本轮覆盖**登录页/账号页两处控件、翻译键、3 个测试文件与上述交接/待办文档；**本轮明确未覆盖**：真机或桌面预览观感（执行会话无设备，按计划 §8.9 状态为部分完成）、真实站点登录/切换/列表请求全流程、探索页与搜索结果页在切站后的实际重搜（页面级手动验证）、87 号 igneous 自动获取（另计划，未触碰 `eh_main_network.dart`/`eh_igneous.dart`/`eh_cookie_management_view.dart`/`account_webview_login.dart`/`ehentai.dart`/`comic_source.dart`）、`docs/架构/01-设计意图手册.md:169` 不改（纯 UI、未改模块契约，按 AGENTS「内部实现微调不机械改架构文档」豁免）。
- 大概执行过程：开工 `git status --porcelain -- <目标文件>` 无输出，抽读 `eh_login_page.dart:161-187`、`accounts_page.dart:319-360` 等计划引用行全部与基线一致；先补翻译键，再改两处 UI，随后写/改测试；期间并行 JS 源会话的未跟踪半成品 `lib/comic_source/js_source/runtime_ops.dart` 引用不存在方法 `decodeImageBytes` / `encodeImage`，导致全项目 `flutter test` 编译失败（非本计划引入），等待该会话修复后重跑；最终定向 58 项全绿、analyze 如上。
- 是否遇到问题：**有**。① 上述并行 `js_source` 半成品编译阻塞（已由并行会话修复，重跑后全绿）；② 测试实现差异（must-fix 前）：`accounts_page_eh_site_switch_test.dart` 的「cookies 区同步」用例原为切换后卸载并重建账号页再断言，独立审查指出其未覆盖 `_requestInfo()` 同页即时刷新、删除 `_requestInfo()` 仍会通过（假绿）；must-fix 修复轮已改为同页等待 `FutureBuilder` 完成后断言（见下方修复轮）；③ `dart:ffi` 的 `Size` 与 Flutter `Size` 重名：`test/eh_site_entry_test.dart:2` 与 `test/accounts_page_eh_site_switch_test.dart:2` 用 `import 'dart:ffi' hide Size`，`test/eh_site_switch_save_failure_test.dart:1` 是普通 `import 'dart:ffi';`（未引用 `Size`，无冲突）。
- 是否有未完成事项（含暂缓原因）：**有**。真机/预览观感未验（无设备，计划 §8.9）；真实站点全流程与探索/结果页实际重搜未验（计划 §7.7 预留）；87 号 igneous 自动获取未开始（依赖本计划合入后串行）；旧复合翻译键「E-Hentai（表站）」「ExHentai（里站）」为**已知死键**，按计划保留、后续专门清理计划处理，不在本计划顺手删。
- 相关文件或结果位置：
  - `lib/pages/online_comic/eh_login_page.dart`（站点分段控件与 `_onSiteChanged`）
  - `lib/pages/accounts/accounts_page.dart`（`_changeSite` 与 EH 行控件）
  - `assets/translation.json`（「表站」「里站」）
  - `test/eh_site_entry_test.dart`、`test/eh_site_switch_save_failure_test.dart`、`test/accounts_page_eh_site_switch_test.dart`
  - 交接文档：`交接文档.md` §136 / §10.2、`交接文档-精简最新版.md` 第 20 条、`交接待办.md` §一 86/87 与 §三 M04
  - 本计划 §11 本段为执行结果。

【经验层 · 按触发条件填】

- 架构决策与理由：
  - 选择仓库既有 `AnimatedSegmentedControl<T>` 而非自造按钮，原因是设置页「删除行为」已是用户参照同款、可复用同一套弹簧动效与无障碍语义，避免引入第二套视觉。
  - 两处写路径统一收敛到 `ComicSourcePreferences.save({20: v}, sourceKey: 'ehentai')` 而非旧 `appdata.updateSettings` 直接赋值，原因是该入口同时提供设置广播、EH 响应缓存清理、`ExploreBindings.refreshContext()` 与展示设置通知；旧路径不广播，会让探索/结果页停留在旧站点。
  - 账号页控件只在 `loggedIn && source.key == 'ehentai'` 时渲染，原因是 `_AccountSourceTile` 是所有源共用的通用组件，未登录时 EH 搜索/探索不可用、避免「没登录却能切站」的误导；按 `source.key` 而非 `source.name` 分支。
  - 被否决方案：在 `_AccountSourceTile` 里加通用「源配置项」抽象（本轮只有一个源、属过度设计）；把登录页整行做成设置项样式（与下方 Cookie 表单风格不一致且窄屏 trailing 只余约 112dp）。
- 接口/行为契约：
  - `settings[20]` 语义：只有显式 `'0'` 是表站，其余（含空串/非法值）都是里站；UI 传给 `AnimatedSegmentedControl.selected` 前必须经 `ehPublicSiteSelected` 归一化为 `'0'/'1'` | 所有读写 `settings[20]` 的 UI/网络代码 | 破坏后 UI 显示表站而请求走里站（静默反向）。
  - `ComicSourcePreferences.save` 的 `sourceKey` 必须为 `'ehentai'`（不能传 null）| 登录页/账号页切换控件 | 传 null 会让所有源 `onlineGeneration+1`，全部探索/结果页无谓重载。
  - 账号页控件必须显式 `SizedBox(width: 96)`（组件无 intrinsic width）且 badge 不套 `Flexible` | `_AccountSourceTile` 的 EH 分支 | 放进无界 `Row` 会布局报错/被压缩；badge 被 Flexible 会换行。
  - `_changeSite` 成功后必须调 `_requestInfo()` | 账号页 EH 分支 | `EhCookieManagementView._values` 是 `late` 字段，不重建则 cookies 区继续显示旧站点值。
- 根因推理链：`flutter test` 全项目编译失败 → 错误定位 `lib/comic_source/js_source/runtime_ops.dart:165/178` 的 `decodeImageBytes`/`encodeImage` 未定义 → `git status` 显示 `lib/comic_source/js_source/` 整目录未跟踪、`comic_source.dart:8` 已 import → 判定为并行 JS 源会话半成品，不是本计划改动；等待其修复（文件从 8338→11223 字节）后重跑通过。测试 5 初次失败 → 输出 `progress=1`（`LinearProgressIndicator`）→ 分析为 `onChanged` 必须在 `runAsync` 真实 zone 内驱动保存，其内部 `_requestInfo` 的 `scheduleMicrotask` 也落在 real zone，fake-async `pump` 无法推进 → 曾改为切换后卸载并重建账号页读取当前站点（产品 `_requestInfo` 未改）；独立审查指出该写法删除 `_requestInfo()` 仍通过（假绿），must-fix 轮改为在 `runAsync` 保存后用「短等待 + pump」轮询驱动同页 `FutureBuilder`，并做反向验证（临时注释 `_requestInfo()` 时用例失败、恢复后通过）。
- 踩坑与「不要再走的路」：
  - `testWidgets` 中直接 `await control.onChanged!(...)` 编译失败（`void` 表达式不能 await），必须 `await (control.onChanged as dynamic)(...)`；且保存落盘要在 `tester.runAsync` 内完成。
  - 账号页测试 harness 若只照抄 `accounts_page_test.dart`，会缺 sqlite 原生库 override、SharedPreferences mock、`ComicSource.init()`、`EhNetwork().cookieJar.dispose()`，`ComicSource.require('ehentai')` 或 `EhNetwork()` 会当场失败；必须按计划 §6.4 C 补齐四项。
  - 内置 R18 源默认 `r18SourcesVisible=false`，账号页不会列出 ehentai；测试必须先 `ComicSourceSettings(... r18SourcesVisible: true).writeTo(appdata.settings)` **并写盘**——只改 live 时首次 `ComicSourcePreferences.save` 的权威是默认数组，会把 221 规范化回关闭并发布，EH 行消失。
  - 直接重复 `pumpWidget` 同类型无 key 的 `AccountsPage` 会复用 `_AccountSourceTileState`/`_infoFuture`，不会重新加载；需要先 pump 一个空 widget 再重建。
  - `pumpAndSettle` 遇到 `FutureBuilder` 的 `LinearProgressIndicator`（不确定动画）会超时；改用固定次数 `pump`。
  - `dart:ffi` 的 `Size` 与 Flutter `Size` 同名，widget 测试使用 `Size` 时须 `import 'dart:ffi' hide Size`。
- 技术约束/铁律：
  - 不得修改并行会话的写域（`lib/comic_source/js_source/`、`comic_source.dart` 等）；遇到其半成品导致编译失败时只等待并报告，不覆盖、不回退。【来源：踩坑归纳 + 用户/lead 明确指示】
  - `settings` 是位置寻址数组：读 `settings[20]` 前必须 `settings.length > 20` 保护，写只能走 `ComicSourcePreferences.save`，不得手工改 `settings[20]` 后 `updateSettings`（新增设置槽只能追加尾部并受布局指纹约束，本轮不新增槽）。【来源：踩坑归纳/计划 §10】
  - 账号页 `_AccountSourceTile` 是所有源共用组件：EH 分支条件必须 `loggedIn && source.key == 'ehentai'`，badge 不套 `Flexible`，控件外层 `SizedBox(width: 96)`。【来源：踩坑归纳】
- 模块职责演变：无新增文件/模块；`_AccountSourceTileState` 新增站点切换动作 `_changeSite`（与 `_openLogin`/`_logout` 同层），登录页 `_EhLoginPageState` 新增 `_onSiteChanged`；翻译文件新增两键。
- 残余风险/未验证假设：
  - 前提 P：紫色滑块与 32 高控件在黑色主题、20sp 标题行旁的真机观感可接受 → 不成立的后果：标题行偏高或控件与 badge 视觉不齐，需按计划 §4 P2 评估 height=28（越界需真机通过） → 验证方式：K30 系列真机或桌面预览逐屏看登录页/账号页。
  - 前提 P：真机点击切换后 `_requestInfo` 在同一 zone 正常重建 `EhCookieManagementView._values` → 不成立的后果：cookies 区显示旧站点值 → 验证方式：真机登录 EH 后展开 cookies，切表/里站观察三项值；本轮 widget test 已用同页等待 `FutureBuilder` 完成的方式验证 `_requestInfo` 即时刷新（反向验证：临时注释 `_requestInfo()` 时用例失败、恢复后通过），真机仍待验。
  - 前提 P：无有效 `igneous` 时切里站的列表/详情请求失败属 87 号补齐前已知中间态 → 不成立的后果：用户误判 86 缺陷 → 验证方式：87 号实现后真机复验；本轮不改 `eh_igneous.dart`/`eh_main_network.dart`。
  - 前提 P：探索页/搜索结果页在切站返回后按新站点重搜（`ExploreBindings` 指纹含 20、`online_search_result_page` 身份含 20）→ 不成立的后果：用户看到旧站点数据 → 验证方式：真机从账号页切站后返回探索/结果页观察请求与列表；本轮只验证 `ehBaseUrl` 与通知触发。

---

### 执行者：executor-86 · 时间：2026-12-07（must-fix 修复轮）

【事实层 · 本次必填】
- 验收/测试流程：
  - must-fix 后重跑 `flutter test test/eh_site_entry_test.dart test/eh_site_switch_save_failure_test.dart test/accounts_page_eh_site_switch_test.dart test/account_webview_login_page_test.dart test/accounts_page_test.dart test/account_entry_consistency_test.dart test/eh_site_test.dart` → **7 文件 58 项全部通过（`+58: All tests passed!`）**；单独复跑 `accounts_page_eh_site_switch_test.dart` 7/7、`eh_site_switch_save_failure_test.dart` 1/1。
  - 反向验证（防假绿）：临时注释 `accounts_page.dart` 的 `_requestInfo()` 后，`切换后 cookies 区同步` 单用例失败（`Found 0 widgets with text "bbb"`）；恢复后通过。证明该用例确实覆盖同页即时刷新。
  - `dart analyze lib` → **No issues found**；`dart analyze test` → **10 个 info，全部在他人文件**（`eh_torrent_network_test.dart` 3 条、`magnet_engine_android_test.dart` 1 条、`settings_operation_queue_notification_page_test.dart` 6 条），本计划触碰文件相关行 **0 行**；5 个触碰文件逐个 `dart analyze <file>` 均 **No issues found**。
- 实际完成了什么：
  - 按审查 must-fix 改法①：`test/accounts_page_eh_site_switch_test.dart` 的「切换后 cookies 区同步」不再卸载/重建页面；在 `runAsync` 内完成切换后，以「每轮 `runAsync` 等待 30ms + `pump`」共 5 轮驱动同页 `FutureBuilder` 的 `_infoFuture`，再展开 `cookies` 断言 `aaa`（表站）→ `bbb`（里站）且 `aaa` 消失。
  - 按 should-fix 1：`test/eh_site_switch_save_failure_test.dart` 与 `test/accounts_page_eh_site_switch_test.dart` 的失败用例补 `control.selected == '0'`（保存失败后控件显示回原档位）。
  - 按 should-fix 2/3/4：§11 补「`EhNetwork` HTML 缓存清理未做自动化验证（`_htmlCache` 无公开读取接口），仅断言广播 `displaySettingsVersion`」；修正 `dart:ffi hide Size` 的实际范围（仅 `eh_site_entry_test.dart:2` 与 `accounts_page_eh_site_switch_test.dart:2` 使用，`eh_site_switch_save_failure_test.dart:1` 为普通 import）；「本轮执行边界」明确 `docs/架构/01-设计意图手册.md:169` 不改（纯 UI、未改模块契约，按 AGENTS「内部实现微调不机械改架构文档」豁免）。
- 本轮执行边界：**本轮覆盖**上述测试修复与 §11 回写订正；**本轮未覆盖**：真机观感、真实站点全流程、探索/结果页实际重搜、87 号 igneous（均同前）；`EhNetwork._htmlCache` 清理无公开读取接口，未做自动化验证。
- 大概执行过程：复现审查结论 → 将 cookies 同步用例改为不重建页面、`runAsync` 短等待 + `pump` 轮询同页 FutureBuilder → 单用例通过 → 临时注释 `_requestInfo()` 反向验证失败 → 恢复产品代码 → 补两个失败用例的档位断言 → 重跑 7 文件命令与 analyze → 回写。
- 是否遇到问题：**无新增**（反向验证暴露的「假绿」已在本轮修复；产品代码无需改动）。
- 是否有未完成事项（含暂缓原因）：同前：真机/预览观感未验（无设备）；真实站点全流程与探索/结果页实际重搜未验；87 号 igneous 未开始；`EhNetwork` HTML 缓存清理未自动化验证（`_htmlCache` 无公开读取接口）。
- 相关文件或结果位置：`test/accounts_page_eh_site_switch_test.dart`（同页刷新用例、失败档位断言）、`test/eh_site_switch_save_failure_test.dart`（失败档位断言）、`lib/pages/accounts/accounts_page.dart`（反向验证时临时注释 `_requestInfo()`，已恢复、无净改动）、本计划 §11 本段。

【经验层 · 按触发条件填】
- 踩坑与「不要再走的路」：仅验证「卸载并重建页面后读到新值」会被生产代码的其它路径满足（本例即使删掉 `_requestInfo()` 也通过），属**假绿**；必须验证同页即时刷新，并用「临时注释被测调用 → 用例必须失败 → 恢复」的反向验证确认断言有效。
- 技术约束/铁律：`onChanged` 驱动的保存仍必须在 `tester.runAsync` 内完成（真实文件 IO）；`_requestInfo()` 触发的同页 `FutureBuilder` 刷新可在 fake-async 测试中用「`runAsync` 短等待 + `pump` 轮询」观测（本轮为 5 轮 × 30ms）；不能用 `pumpAndSettle`（`LinearProgressIndicator` 无限动画会超时）。【来源：踩坑归纳】
- 残余风险/未验证假设：前提 P：真机同 zone 下 `_requestInfo()` 的重建行为与测试观测一致 → 不成立的后果：cookies 区仍显示旧站点值 → 验证方式：真机登录 EH 后切表/里站观察 cookies 区；`EhNetwork._htmlCache` 清理无法从公开接口观测，仅由 `ComicSourcePreferences.save` 的既有实现保证。
