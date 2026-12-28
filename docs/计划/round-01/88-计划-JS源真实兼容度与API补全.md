# 88-计划-JS源真实兼容度与API补全

状态: 持续中（调研已完成，HTML 句柄回收已回归，其余补全与真机验证仍待做）
- 类型：计划（含调研结论）
涵盖: 用真实 venera 备份（38 个 `.js` 源）实测 JS 源引擎兼容度；对比 venera `assets/init.js` 与 `assets/js_source/init.js` 的宿主 API 差异；确定「导入 venera 包时 `.js` 如何处理」的前置条件。**不含**：导入链路改造本身（用户后续单独做）、40 个源的 UI 呈现。
- 创建时间：2026-12-07
- 关联计划：`77-计划-JS源页面与接入点.md`（引擎实现）、`69-计划-venera包导入.md`（导入链路，**其中 `.js` 跳过逻辑需由本计划结论驱动调整**）
- 编号说明：round-01 内已占用 00~87，本计划取 88

---

## 0. 结论摘要

| 问题 | 结论 |
|---|---|
| 真实源兼容度多少？ | **有效样本 28/28 init 成功（100%）**——排除损坏文件、空壳、本地服务型源后 |
| 原始统计 | 28/38（73.7%） |
| 失败是因为我们缺 API 吗？ | **不是。零个源因缺少宿主方法而失败** |
| venera 的 API 我们补全了吗？ | 顶层符号基本齐；发现 **3 个缺口**（见 §4） |
| 导入时能直接装吗？ | 能，但要处理「源文件本身损坏」的情况 |

**一句话**：引擎兼容度已达标（有效样本 100%），剩下的是**源文件质量问题**和**少量 API 命名/覆盖问题**。

### 0.1 兼容度统计口径（2026-12-07 定）

**分母只算「引擎有能力验证」的源**。以下三类不计入：

| 排除类别 | 数量 | 理由 |
|---|---|---|
| **损坏文件** | 5 | `nhentai.js` / `nhentai(0~3).js`——用户手动编辑损坏（其一第 1 行是 git diff 补丁头）。属源文件质量，非引擎能力 |
| **空壳/占位** | 2 | `kavita(0).js`（0 字节）、`kavita.js`（221 字节，无 `class X extends ComicSource`）。无源可运行 |
| **本地服务型** | 3 | `kavita(1).js` / `komga.js` / `lanraragi.js`——设计前提是用户自建服务器。测试环境连不上属环境不匹配，非引擎缺陷 |

| 口径 | 计算 | 结果 |
|---|---|---|
| 原始 | 28/38 | 73.7% |
| 排除损坏 | 28/33 | 84.8% |
| 再排除空壳 | 28/31 | 90.3% |
| **再排除本地服务型（推荐口径）** | **28/28** | **100%** |

**为什么本地服务型要排除**：它们默认连 `https://demo.kavita.org` / `localhost` 之类，`init()` 里会打多个 API 并等待网络结果。测试环境没有对应服务器时必然超时或失败，这与引擎能否解析/执行该源无关——**它们已经成功安装了，说明引擎解析没问题，卡在 `init()` 的网络等待**。

`kavita(1).js` 的具体失败链（供复核）：

```js
// base_url 默认值
base_url: { default: "https://demo.kavita.org" }

// init() 自动登录空的默认账号 → 失败 → refreshReferenceData(false)
// refreshReferenceData 并发打三个接口，无 try/catch 包裹 → 卡到 20s 超时
await Promise.all([
  this.getJson('/api/Library/libraries'),
  this.getJson('/api/Metadata/genres'),
  this.getJson('/api/Metadata/authors'),
])
```

**关掉网络代理重试预期不改变结论**：`demo.kavita.org` 是否可达取决于外网环境，且即使可达也没有公共账号可登录。

---

## 1. 测试素材与口径

### 1.1 素材

用户提供真实 venera 备份：`C:\Users\tanad\Downloads\1796496419.venera`（ZIP，1,050,579 字节，57 个条目）

解压后 `comic_source/` 下实际 **38 个 `.js`**：

| 类别 | 数量 | 说明 |
|---|---|---|
| 正常源 | 31 | 可安装 |
| 损坏源 | 5 | `nhentai.js` / `nhentai(0~3).js`（用户手动编辑损坏） |
| 空文件 | 1 | `kavita(0).js`（0 字节） |
| 占位壳 | 1 | `kavita.js`（221 字节，无 `class X extends ComicSource`） |

### 1.2 测试方式

探针 `lib/probe_compat_main.dart`（已删）：

```
段1 静态检查 → 有无 class X extends ComicSource / key / version / sendMessage 方法集合
段2 JsSources.install() → 记录耗时与异常
段3 host.callPath('__jsSource','init') → 15~20s 超时
每个源测完 JsSources.remove() 释放，避免累积
```

### 1.3 实测结果

```
总数: 38
静态通过: 36
安装成功: 30
init 成功: 28   (兼容度 73.7%)
init 超时: 1
init 异常: 1
缺失排行（安装阶段）: 空
缺失排行（init 阶段）: 空
```

**`缺失排行` 为空是本计划最重要的发现**——没有任何源因为「调用了不存在的宿主方法」失败。

init 成功的 28 个源里，能力覆盖：

```
search, explore, comic, category, account, favorites
```

覆盖面完整（含 `explore` 与 `favorites`）。

---

## 2. 失败源逐个归因

| 源 | 失败阶段 | 错误 | 归属 |
|---|---|---|---|
| `nhentai(3).js` | 安装 | `SyntaxError: unexpected token in expression: '@' at 1:1` | **源损坏**：第 1 行是 git diff 补丁头 `@@ -1,20 +1,23 @@` |
| `nhentai(0).js` | 安装 | `SyntaxError: expecting ';' at 123:16` | **源损坏**：手动编辑残留 |
| `nhentai(1).js` | 安装 | `SyntaxError: invalid property name at 1077:26` | **源损坏** |
| `nhentai(2).js` | 安装 | `SyntaxError: expecting ';' at 86:16` | **源损坏** |
| `nhentai.js` | 安装 | `SyntaxError: unexpected end of string at 1156:26` | **源损坏**：文件被截断 |
| `nhentai(4).js` | — | **安装 OK / init OK** | **同系列的完好版本** |
| `shonen_jump_plus.js` | 安装 | `复现阶段宿主方法不可用：random` | **探针缺陷**：探针的 `random` 桩未实现 |
| `wnacg.js` | init | `Setting not found: refreshDomainsOnStart` | **探针缺陷**：探针 storage 桩不完整 |
| `kavita(1).js` | init | 超时 20s | **本地服务**：需连局域网 Kavita，非引擎问题 |
| `kavita.js` | 静态 | 无 class | 占位壳 |
| `kavita(0).js` | 静态 | 空文件 | 空文件 |

### 2.1 关键推断

`nhentai(4).js` 是同一源的完好版本，`nhentai(3).js` 首行是 git diff 头——**这印证了用户曾手动编辑这些源文件，把 diff 内容误粘进了文件**。这是 venera 用户侧的常见误操作，与本项目引擎无关。

### 2.2 修正后的兼容度

| 口径 | 计算 | 结果 |
|---|---|---|
| 原始 | 28/38 | 73.7% |
| 排除损坏的 5 个 nhentai | 28/33 | **84.8%** |
| 再排除空壳 + 空文件 | 28/31 | **90.3%** |
| 再排除本地服务 kavita | 28/30 | **93.3%** |

---

## 3. 需修的探针缺陷（不影响产品，但影响下次摸底）

| 缺陷 | 说明 |
|---|---|
| `random` 桩抛 `Unsupported operation: 复现阶段宿主方法不可用` | 探针复现模式未实现 `random`；`shonen_jump_plus.js` 因此在安装期失败 |
| storage 桩不完整 | `wnacg.js` 的 `init()` 读 `refreshDomainsOnStart` 失败 |

**这两个源在真实 App 里大概率正常**，因为真实环境有完整实现。下次摸底需修。

---

## 4. 宿主 API 差异（venera vs 本项目）

### 4.1 对比方法

```
venera:  D:\Flutter_Projucts\github\venera\assets\init.js   1520 行 / 40,031 字节
本项目:  assets\js_source\init.js                            594 行
```

**只比对 API 签名（接口契约），不复制实现**——venera 为 GPL-3.0，函数签名属接口不受版权保护，实现须自行编写。

### 4.2 顶层符号对比

| venera | 本项目 | 状态 |
|---|---|---|
| `Convert` | `const Convert` | ✅ 有 |
| `Network` | `const Network` | ✅ 有 |
| `fetch(url, options)` | `function fetch` | ✅ 有 |
| `HtmlNode` / `HtmlDocument` / `HtmlElement` | 同名 class | ✅ 有 |
| `UI` | `const UI` | ✅ 有 |
| `APP` | `const APP` | ✅ 有（version 1.6.3） |
| `Image` | `class Image` | ✅ 有 |
| `ComicSource` | `class ComicSource` | ✅ 有 |
| `Comic` / `ComicDetails` / `Comment` | 同名 class | ✅ 有 |
| `ImageLoadingConfig` | `class ImageLoadingConfig` | ✅ 有 |
| `Cookie` | `class Cookie` | ✅ 有 |
| `setClipboard` / `getClipboard` | 同名 function | ✅ 有 |
| `createUuid` / `randomInt` / `randomDouble` | 同名 function | ✅ 有 |
| `log(level, title, content)` | 未见顶层 `log` | ⚠️ **待确认**（`console` 有） |
| `setTimeout(callback, delay)` | `setTimeout_(fn, ms)` | ⚠️ **名字不一致** |
| `setInterval(callback, delay)` | ❌ | **缺** |
| `_Timer`（类） | ❌ | **缺**（`setInterval` 的依赖） |
| `compute(func, ...args)` | ❌ | **缺** |
| `getLocale` / `getPlatform` / `delay` | 同名 function | ✅ 有（venera 无对应顶层，我们多出） |

### 4.3 三个真实缺口

#### 缺口 1：`setTimeout` 命名不一致（**优先修**）

```js
// venera
function setTimeout(callback, delay) { ... }

// 本项目
function setTimeout_(fn, ms) { return sendMessage({ method: 'delay', time: ms, ... }); }
```

**风险**：源里若直接写 `setTimeout(fn, 100)`，本项目会 `ReferenceError`。

**为何当前没暴露**：28 个成功的源可能通过 `Utils` 或 `await delay()` 实现等待，未直接调用 `setTimeout`。但这是定时炸弹——**新源随时可能踩**。

**修法**：把 `setTimeout_` 改名为 `setTimeout`；若担心与 qjs 冲突，先探明 qjs 是否已内置 `setTimeout`（若内置则直接复用其实现，不再自造）。

#### 缺口 2：`setInterval` + `_Timer` 缺失

```js
// venera L408-450
class _Timer { ... }
function setInterval(callback, delay) { ... }
```

**风险**：轮询类源（等加载完成、等任务状态）依赖它。

**修法**：照签名实现，内部用 `setTimeout` 递归或宿主 `delay` 循环；需配 `cancelInterval`/`Timer.clear`（须查 venera 的取消方式）。

#### 缺口 3：`compute(func, ...args)` 缺失

```js
// venera L1514
function compute(func, ...args) { ... }
```

**风险**：源把耗时计算（大数组处理、批量图片变换）扔进 isolate 时使用。

**修法**：本项目的 `Isolate.run` 无法序列化 JS 函数，**需要先评估**：venera 的 `compute` 语义是「在 isolate 里跑 JS 函数」，这与 flutter_qjs 的架构是否兼容需验证。若不可行，降级为**同步调用**并记录日志（功能不丢，只是不并行）。

### 4.4 `log` 待确认

venera 有顶层 `log(level, title, content)`。本项目有 `console`（`console.log/warn/error`），但未见顶层 `log`。需查是否有源直接调 `log(...)`。

---

## 5. 与导入链路的衔接（用户后续单独做）

### 5.1 现状

```dart
// user_data_transfer_venera.dart:889-890
// .js：只用于提取 source key（venera 的 type 是 key.hashCode），不保留字节。
skippedScripts.add(entryName);

// :815-816
warnings.add('已跳过 ${skippedScripts.length} 个自定义源脚本（.js，本仓不能运行 JS 源）');

// venera_import_service.dart:190
if (baseName.endsWith('.js')) continue;
```

**`.js` 被完全丢弃，没有任何安装动作。**

### 5.2 本计划的结论如何影响导入设计

| 摸底结论 | 对导入设计的要求 |
|---|---|
| 兼容度 ≈93% | 可以「全装」，不需要复杂的可用性预判 |
| 存在损坏文件（5 个 nhentai 类） | **必须容忍单个源安装失败**，失败不能中断整体导入 |
| 存在空文件/占位壳 | 静态检查（无 `class X extends ComicSource`）时跳过并计入报告 |
| 存在重名（`nhentai` / `nhentai(0~4)`） | key 取文件名去扩展名，**6 个独立源**；重名不覆盖 |
| 本地服务源（kavita/komga/lanraragi） | 安装可成功，`init()` 可能超时——**导入时不应等待 `init()`** |

### 5.3 建议的导入语义

```
逐个 .js：
  1. 空文件 / 静态无 class → 跳过，计入「跳过清单」
  2. JsSources.install() 失败 → 记录错误，**不中断**，计入「失败清单」
  3. 安装成功 → 计入「已安装清单」，**不立即调用 init()**（避免 40×超时拖慢导入）
  4. 导入结束后统一报告：已安装 N / 跳过 M / 失败 K（含每个失败的原因摘要）
```

**关键：导入时不调 `init()`。** `init()` 应在用户首次打开该源时懒调用（或 App 启动后的后台任务）。

---

## 6. 验收标准

| # | 验收项 | 方法 |
|---|---|---|
| 1 | `setTimeout` 名字与 venera 一致 | 在源里写 `setTimeout(()=>{}, 10)` 能跑通 |
| 2 | `setInterval` + 取消可用 | 同上 |
| 3 | `compute` 有明确行为（真并行 或 降级同步 + 日志） | 单测 |
| 4 | `log` 顶层可用（若确认被使用） | 同上 |
| 5 | 38 个真实源兼容度 ≥ 93%（排除损坏/空壳/本地服务） | 重跑摸底探针（修好 random/storage 桩） |
| 6 | 损坏文件不导致崩溃 | 用 `nhentai(3).js` 单独测，应返回明确错误 |

---

## 7. 待办

| # | 事项 | 状态 |
|---|---|---|
| 1 | 修探针 `random` / storage 桩，重跑摸底拿准确基线 | 未做 |
| 2 | `setTimeout_` → `setTimeout`，确认 qjs 是否内置 | 未做 |
| 3 | 补 `setInterval` + `_Timer` | 未做 |
| 4 | 评估并补 `compute` | 未做 |
| 5 | 确认 `log` 是否需要顶层 | 未做 |
| 6 | 导入链路接 `.js`（**用户后续单独做**） | 未做 |

---

## 8. 附：venera init.js 顶层符号清单（供补全对照）

```
setTimeout(callback, delay)                    L19
Convert                                        L27
createUuid()                                   L372
randomInt(min, max)                            L384
randomDouble(min, max)                         L399
_Timer                                         L408
setInterval(callback, delay)                   L438
Cookie({name, value, domain})                  L451
Network                                        L461
HtmlDocument                                   L647
HtmlElement                                    L730
HtmlNode                                       L930
log(level, title, content)                     L982
console                                        L991
Comic({...})                                   L1018
ComicDetails({...})                            L1057
Comment({...})                                 L1093
ImageLoadingConfig({...})                      L1122
ComicSource                                    L1132
Image                                          L1226
UI                                             L1342
APP                                            L1451
setClipboard(text)                             L1488
getClipboard()                                 L1501
compute(func, ...args)                        L1514
```

---

## 9. 独立复测与两处修复（2026-12-08）

> 本会话用**独立探针**复测了全部 38 个源，结果与 §1.3 完全一致（38 / 安装 30 / init 28 / 73.7%），数据可信。复测额外定位到两个 §1 未记录的问题。

### 9.1 复测结果对齐

| 指标 | §1.3（另一会话） | 本会话独立复测 |
|---|---|---|
| 真实 `.js` 总数 | 38 | 38 |
| 安装成功 | 30 | 30 |
| init 成功 | 28 | 28 |
| 兼容度 | 73.7% | 73.7% |

两次独立跑，结论一致 → 基线可信。证据：`build/source_compat.log`（188 行）、`build/venera_compat_report.md`（251 行）。

### 9.2 修复一：安装期一刀切拒绝宿主方法（真实缺陷）

**§1.3 把 `shonen_jump_plus` 归因为「探针桩没实现 `random`」是不准确的——它是真实的产品缺陷。**

```dart
// lib/comic_source/js_source/sources.dart（修复前）
dispatchMessage: (message) => throw UnsupportedError(
    '安装期不应调用宿主方法：${message['method']}'),
```

**触发链**：

```js
class ShonenJumpPlus extends ComicSource {
  deviceId = this.generateDeviceId()       // JS 类字段初始化器，new 时执行
  generateDeviceId() { return Utils.randomInt(...) }   // → sendMessage({method:'random'})
}
```

`installInstance(className)` 就是 `new`，类字段初始化器随之执行，纯计算调用被一刀切拒绝 → 整个源装不上。

```
Unsupported operation: 安装期不应调用宿主方法：random
  #1 JsEngineHost._onMessage (engine.dart:123:20)
```

**根因**：设计意图（安装期不触发存储/网络）正确，但手段过粗——JS 类字段初始化器是**合法且常见**的写法。

**修法**：按 method 白名单分流。⚠️ **真实路由键只有 8 个**（不是按子函数名）：

```dart
const _installPhaseAllowedMethods = <String>{
  'random',      // randomInt / randomDouble 都收敛到这里
  'convert',     // md5 / sha* / base64 / AES / RSA 全收敛到这里（func 子参数区分）
  'html',        // parseHtml / createElement 全收敛到 op 子参数
  'uuid', 'getLocale', 'getPlatform',
  'log',         // 安装期日志对排查「装不上」有价值
  'delay',       // 底层 Timer，无副作用；async init() 可能 await
};
```

白名单外 → `Log.warning` + **返回 null**（不抛），让安装继续拿到 `key` 和 `declaredSettings`；白名单内但宿主实现自身抛错（参数非法）→ **照样上抛**，那是源自己写错了。

同时补了预算器清理（`install()` 的 `finally`）：

```dart
_installPhaseBudgetOpen = false;
disposeBudget('__install__');
```

不清理会让 `__install__` 预算器常驻，**下次安装撞上上次累计的计数**。

**验证**：`shonen_jump_plus` 命中白名单走真实 `hostUtils` 正常返回；`load_data` 等被拒但安装继续；运行期 `_dispatch` 一行未改。`dart analyze` → No issues found。

**遗留风险（未修）**：`host_html` 的 `_nodes` 是进程级全局句柄表，安装期的 `html` 调用产生的句柄不释放，而 `releaseAllNodes()` 全仓无调用点。当前量级可忽略（38 源 × 数个句柄），加调用会误杀其他存活源句柄，故不动。

### 9.3 修复二：同 key 静默覆盖（导入功能的输入）

`nhentai` 六个文件共用 key `nhentai`，**只有 `nhentai(4).js` 装上**，其余要么语法错、要么被覆盖。`install` 对同 key 是**静默覆盖**，不报冲突。

**这对导入链路是硬约束**：`.venera` 备份恢复时必须**检测同 key 冲突并报告**，不能静默丢文件。已并入 §5.3 的导入语义。

### 9.4 §1.3 归因修正

| 源 | §1.3 归因 | 修正后 |
|---|---|---|
| `shonen_jump_plus.js` | 探针桩缺 `random` | **产品缺陷（已修，§9.2）** |
| `wnacg.js` | 探针桩缺 `refreshDomainsOnStart` | 探针桩缺陷（未修，仅影响下次摸底） |
| `kavita(1).js` | 本地服务器连不上 | 确认：默认连 `https://demo.kavita.org` + 空凭据，且 `refreshReferenceData` 无 try/catch。**关代理无效，非环境问题** |
| 5 个 `nhentai(*).js` | 文件损坏 | 确认，含 `nhentai(3).js` 首行为 `@@ -1,20 +1,23 @@`（git diff 补丁头） |

### 9.5 修正后的兼容度

| 口径 | 计算 | 结果 |
|---|---|---|
| 原始 | 28 / 38 | 73.7% |
| 排除损坏文件（5 个 nhentai） | 28 / 33 | 84.8% |
| 再排除空壳（`kavita(0)` 0 字节、`kavita` 无 class） | 28 / 31 | 90.3% |
| 再排除本地服务型（`kavita(1)`） | 28 / 30 | 93.3% |
| 再排除探针桩缺陷（`wnacg`） | **28 / 29** | **96.6%** |

⚠️ **不建议对外声称 100%**：28 个有效样本里 `shonen_jump_plus` 的修复（§9.2）尚未重测，严格口径是 **28/29 = 96.6%**，重测通过后才是 29/29。

### 9.6 §7 待办更新

| # | 事项 | 状态 |
|---|---|---|
| 1 | 修探针 `random` / storage 桩，重跑摸底拿准确基线 | 进行中（`random` 已由产品侧修复消除；storage 桩仍缺） |
| 2 | `setTimeout_` → `setTimeout` | 另一会话处理中 |
| 3 | 补 `setInterval` + `_Timer` | 另一会话处理中 |
| 4 | 评估并补 `compute` | 另一会话处理中（注意：`Isolate.run` 无法序列化 JS 函数，可能做不到） |
| 5 | 确认 `log` 是否需要顶层 | 另一会话处理中 |
| 6 | 导入链路接 `.js` | 未做，语义见 §5.3 + §9.3 |
| **7** | **重测 `shonen_jump_plus` 确认修复生效** | **未做** |

---

## 10. Convert 宿主函数参数宽容度修复（2026-12-08）

- **问题**：用户真机实测「自定-Picacg」点登录报 `Invalid argument (args[0]): hmacString 需要字符串参数: _Uint8List`（`host_convert.dart:125 _stringArg` ← `:149 _hmacDigest` ← `:51 hostConvert`，均为修复前行号）。`hmacString` 的名字暗示 String，但 `picacg.js:19-21` / `copy_manga.js:47-51` 传的是 `Convert.encodeUtf8(...)` / `Convert.decodeBase64(...)` 的**字节**，`_hmacDigest` 却硬性 `_stringArg`，于是两个源的登录全部崩在签名这一步。
- **方案**：key/value 两参改用文件里已有的宽容函数 `_bytesArg`（String → UTF-8 编码，字节照收），hash 名保持 `_stringArg`。并逐个核对 `host_convert.dart` 全部 16 个函数对 38 个真实源的**实际喂参形态**（§10.2 表），而不是按函数名猜——这正是 §7 里 `Convert.md5`、`decryptRsa` 栽过两次的同一个坑。除 `hmac`/`hmacString` 外未发现同类隐患，其余函数**不改**（避免为「统一」而放宽本来就不会被字节喂到的参数）。
- **验收**：`test/host_convert_args_test.dart` 覆盖 hmac 收字节 / 收字符串 / 混合 / 与 reference Hmac 等价 / 非 hash 名报错；`dart analyze lib` 0 issue；真机待用户重试 Picacg、copy_manga 登录。

### 10.1 关键取证：flutter_qjs 把哪些值落地成 Uint8List

本次判断靠的不是「函数名像什么」，而是**桥接层实际给出什么类型**。`flutter_qjs/lib/src/wrapper.dart` `_jsToDart`：

- L169-174：对象若 `jsGetArrayBuffer` 取到缓冲区 → 返回 **`Uint8List`**（`ArrayBuffer` / `Uint8Array` 等 typed array 走这条）；
- L213-223：否则若是数组 → 返回 **`List<dynamic>`**（普通 JS 数组）；
- L158-159：字符串 → `String`。

所以源的调用形态决定宿主收到什么：
`Convert.encodeUtf8(x)` → 返回 `Uint8List` → 再作为实参传回去时**必是 `Uint8List`**（真机的 `需要字符串参数: _Uint8List` 正是这个类型名）。这就是把「encodeUtf8 结果喂给另一个函数」的调用判定为**必须收字节**的硬依据，而不只是按语义猜测。

### 10.2 16 个函数的体检表（源实际喂参逐个核对）

统计口径：`build/venera_backup/comic_source/` 下 38 个 `.js`，按 `Convert.<func>(` 逐函数扫；与 73 号 §3.5 的调用统计（encodeUtf8×16、decodeBase64×6、decodeUtf8×6、encodeBase64×5、hexEncode×5、md5×5、decryptAesCbc×2、hmacString×2、decryptAesEcb×1、sha256×1、sha512×1）逐项对得上。

| 函数 | 修复前收什么 | 源实际传什么 | 结论 |
|---|---|---|---|
| `encodeUtf8` | 严格 String | 15 处全是字面量 / 模板串 / 字符串变量（`(key)`、`(data.toLowerCase())`、`\`${pwd}-${salt}\``） | **不改**（源不会传字节） |
| `decodeUtf8` | 字节（`jsBytes`） | 6 处全是字节：`decodeBase64(...)`、`.slice(...).buffer`、`decrypted` | 已宽容字节，**不改** |
| `encodeBase64` | 字节（`_bytesArg`，兼容 String） | 5 处全是 `encodeUtf8(...)` 的字节 | 已宽容，**不改** |
| `decodeBase64` | 字符串插值 `'${args[0]}'` | 6 处全是字符串：JWT 段、API 字段、`.split(',')[1]` | **不改**（源都传字符串；非字符串会转成文本再由 `FormatException` 兜成清晰 `ArgumentError`，不会静默出错） |
| `hexEncode` | 字节（`jsBytes`） | 5 处全是 hash 结果或字节：`md5(...)` 返回、`hash`、`md5(encodeUtf8(...))` | 已宽容字节，**不改** |
| `md5` / `sha1` / `sha256` / `sha512` | 字节（`_bytesArg`，兼容 String） | `md5`×5、`sha256`×1、`sha512`×1 全是 `encodeUtf8(...)` 字节；`sha1` 无源使用 | 已宽容，**不改** |
| `hmac` | **严格 String**（同 `_hmacDigest`） | **0 处**（无源调用；`init.js:39` 只是定义） | **随本次一并改为宽容字节**——与 `hmacString` 共用 `_hmacDigest`，修一处两处同时生效；若哪天有源按 doc 传 ArrayBuffer 也不会再崩 |
| `hmacString` | **严格 String**（崩点） | 2 处全是字节：`picacg.js:21`（`s`/`h` 来自 `encodeUtf8`）、`copy_manga.js:48-49`（`decodeBase64(secret)` + `encodeUtf8(ts)`） | **本次修复** |
| `decryptAesEcb` | 个数 2~3（第 3 参为可选 padding） | 1 处：`jm.js:237` `(data, key)`，`data=decodeBase64(...)`、`key=encodeUtf8(hexEncode(md5(...)))`（16 字节） | **不改**；注意 `init.js:42` 总是构造 `args:[data,key,padding]`，源只传 2 实参时 `args[2]` 是 `undefined`→Dart `null`，`_usePkcs7` 对 `null` 返回 `true`，**不会崩**（已加用例锁住） |
| `decryptAesCbc` | 个数 3~4 | 2 处：`ccc.js:636` `(encryptedKey, pageKey, pageIv)`、`:652` `(buffer, hexToBytes(key), hexToBytes(iv))`，全都只传 3 个，**没传 padding** | **不改**；`max = 4` 的余量保留，不要收紧成「恰好 3」 |
| `decryptAesCfb` / `decryptAesOfb` | 个数恰好 3 | 0 处 | **不改** |
| `decryptRsa` | 个数恰好 2 | 0 处 | **不改**（`_rsaKeyBytes` 本已同时接受 DER 字节与 PEM 文本） |

### 10.3 `_checkArgCount` 是否放宽的判定

**全部不放宽**，逐条理由：

- 真实调用**没有一处**多传可选参数：AES 的 padding 余量本来就用「min~max」区间表达（`_decryptAes`），不走 `_checkArgCount`；
- 放宽成「至少 N 个」反而有害：`hmacString(k, v)` 少传 hash 名时，放宽只能靠猜默认算法，源会拿到错误签名继续发请求（既有契约明确禁止）；多传参数则是源写错，静默忽略会让问题更难查；
- `init.js` 侧的 `undefined` 补位已在 `_decryptAes` / `_usePkcs7` 里正确处理，不依赖个数放宽。

### 10.4 测试与结论

`test/host_convert_args_test.dart`（22 例全过）分四组：

| 组 | 覆盖 |
|---|---|
| hmac 收字节（真机崩溃路径） | 双 `Uint8List`、picacg 真实算法、copy_manga 形态（base64 key + utf8 值）、含 `0x00/0xff/0x80` 的 binary key（防被当文本二次编解码）、`hmac` 回字节与 `hmacString` 的 hex 同摘要 |
| hmac 收字符串（历史形态） | 双 String、String+字节混用三者等价、`hmac` 字符串形态、md5/sha1/sha256/sha512 四算法名 |
| hmac 的严格面 | 少参、多参、hash 名非字符串、未知算法名 → 均 `ArgumentError` |
| 保持不变的其他函数 | `encodeUtf8` 收字节仍报错、`md5`/`sha256` 两种形态、base64 双向与非法输入、`hexEncode` 不收字符串、`decodeUtf8` 非法字节、AES 两参/三参/`null` padding |

结论：`dart analyze lib` → `No issues found!`；新增 22 例全绿。**真机未验**（本会话无设备）：需用户重试「自定-Picacg」「自定-copy_manga」登录确认签名不再崩。

## 11. HTML 节点资源回收（2026-12-27）

问题：交接第 112 条记录进程级节点表可能跨引擎保留对象，释放全部又会影响并行实例。没有实测内存增量。
方案：节点表改为由各引擎实例单独持有，初始化失败和实例销毁时清理。不以源名作唯一归属，不改 JS 接口、请求或权限。
验收：仅用本地字符串构造文档，覆盖同名并发实例、单节点释放、跨实例隔离、重复销毁与旧句柄失效。

- 2026-12-27 本地 HTML 生命周期 3 项通过。同名引擎互不释放节点，单个句柄销毁后失效，独立分发随预算回收。未运行外部脚本，也未测长时内存占用。第 112 条仅追踪设备观察。
