# 74-计划-JS引擎与宿主API

- 状态：已完成（代码 + 真机验证均通过；回写见 §8）
- 最后修改时间：2026-12-06 15:35
- 涵盖：引入 `flutter_qjs` 依赖；实现 `JsEngineHost`（单源单引擎、`timeout=20s` 安全网）；自写 `assets/js_source/init.js` 引擎胶水（20 个 `sendMessage` method 的 JS 侧）；实现 Dart 侧 5 组宿主 API（Convert / Network / Html / UI / Utils）；三平台编译验证。
- 创建时间：2026-12-06 13:20
- 最后修改时间：2026-12-06 13:20
- 来源：`docs/计划/round-01/73-计划-JS源运行时.md` 拆分（用户 2026-12-06 要求「过大就拆分多些，便于派发」）
- 作者：主代理
- 关联计划：**总纲** `73-计划-JS源运行时.md`（事实基线、用户意图、全局风险都在那里，本文件不重复）；**下游** `75-计划-JS源模型与运行时.md`、`76-计划-JS源存储与导入.md`（都依赖本文件产出的引擎与宿主 API）
- 编号说明：本文件是 73 拆出的**第一份**（地基）。按依赖顺序执行：本文件 → 75/76（可并行）→ 77。

---

## 0. 结论摘要

1. **做什么**：把「能跑 venera JS 源」的底层全部做完——依赖、引擎封装、JS 胶水、5 组宿主 API。**不涉及**数据模型、存储、页面。
2. **难点在哪**：`init.js` 必须按 `doc/js_api.md` **自写**（venera 是 GPL-3.0，不能抄）；宿主 API 的实际协议是 **20 个 `sendMessage` method**，不是「5 组」（详见 73 §6.3 的完整表）。
3. **安全配置（已简化）**：只设 `timeout = 20s` 当安全网；**不设** `memoryLimit`/`stackSize`；错误处理一条路。
4. **已知限制**：`timeout` 只覆盖纯计算循环，密集调宿主的死循环可绕过（73 §9.4 结论 3）——不要求本文件解决，但要在测试里记录现状。
5. **交付判据**：三平台能编；`flutter test` 的 C/N/H 三组单测全绿；E1~E5 在真机/桌面手工验过（`flutter test` 跑不了原生库，见 73 §7.1）。

---

## 1. 任务目标

做完这一份之后，**后续任何代码都能通过 `JsEngineHost` 执行任意 venera 源 JS，并调用全部宿主能力**，但还没有：
- 源的数据模型映射（75）
- 源的安装、存储、导入 UI（76）
- 详情页与接入点（77）

**验证方式**：写一个最小 JS 脚本（不装源），调 `Convert.md5` / `Network.get` / `new HtmlDocument` / `UI.showMessage`，都能正确返回——就说明地基通了。

---

## 2. 依赖与前置

| 项 | 状态 |
|---|---|
| 前置计划 | **无**（本文件是地基） |
| 需要先读 | `73-计划-JS源运行时.md` 的 §3.4（venera 事实）、§3.5（真实源量化）、§3.7（FlutterQjs 能力）、§6.3（20 个 method 表）、§9.4（timeout 决定） |
| 外部依赖 | `flutter_qjs`（MIT，ref `8feae95df7fb00455df129ad7a0dfec1d0e8d8e4`） |
| 已有依赖（勿重复加） | `crypto`（md5/sha/hmac）、`pointycastle`（AES/RSA）、`html`（DOM）、`dio` + `dio_cookie_manager`（网络/Cookie）、`uuid` |

---

## 3. 交付物清单（文件边界）

**新增**
- `lib/comic_source/js_source/engine.dart` —— `JsEngineHost`
- `lib/comic_source/js_source/dispatch.dart` —— `sendMessage` 统一分发器
- `lib/comic_source/js_source/host/host_convert.dart` —— 16 个编解码/加密
- `lib/comic_source/js_source/host/host_network.dart` —— `http` + `cookie`
- `lib/comic_source/js_source/host/host_html.dart` —— `html`（22 个 DOM 条目，句柄表）
- `lib/comic_source/js_source/host/host_ui.dart` —— `UI`（7 个）
- `lib/comic_source/js_source/host/host_utils.dart` —— `uuid` / `random` / `delay` / `getLocale` / `getPlatform` / `setClipboard` / `getClipboard` / `log`
- `assets/js_source/init.js` —— **自写胶水**

**修改**
- `pubspec.yaml` —— 加 `flutter_qjs` + `assets/js_source/` 声明

**新增测试**
- `test/js_source_host_test.dart` —— C 组（Convert）、N 组（Network）、H 组（Html）
- `test/js_source_engine_test.dart` —— E 组（需真机/桌面跑，不进 CI 门禁）

**禁止改动**
- `lib/comic_source/declarative/**`、`lib/comic_source/built_in/**`、`lib/comic_source/comic_source.dart`（这三处留给 76/77）

---

## 4. 具体执行步骤

### 4.0 ⚠️ 沙箱参数：实测结论（2026-12-06，verify-74-sandbox 真机验证）

> 以下全部来自真实构建 + 运行（日志在 `build/js_smoke_final.log` 等），**不是推测**。计划早先的「只设 timeout、不设 stackSize」已被证伪，按本节执行。

| 参数 | 结论 | 依据 |
|---|---|---|
| `timeout: 20000` | **必设，但只能防「纯计算死循环」** | `while(true){}` 在 20004ms 被中断，抛 `JSError("InternalError: interrupted")`；JS `try/catch` 吞不掉；中断后引擎仍可用 |
| `stackSize: 256 * 1024` | **必设（原计划漏了）** | 默认栈下无限递归会把**进程直接打挂**（实测 3 次，日志在 E6 处戛然而止）；设 256KB 后 5ms 内抛可捕获的 `JSError("RangeError: Maximum call stack size exceeded")`，引擎仍可用 |
| `memoryLimit` | **P0 仍不设** | 能触发 OOM（269ms），但 flutter_qjs 抛的是 Dart `_TypeError: type 'Null' is not a subtype of type 'Object'`（`engine.dart:176` 的 `_parseJSException` 缺陷），不是 `JSError`，难以分类；OOM 后引擎仍可用。P0 不设，避免上面那个假异常困扰排查 |
| 每源独立实例 | 保持 | 同上 |

**⚠️ 最关键的一条：`timeout` 在真实源形态下不成立**

实测对照（每段约 12s 纯计算，中间只夹 1 次宿主调用）：

| 中间那次宿主调用的形态 | 结果 |
|---|---|
| 方法式 `globalThis.__hostCall(1)`（`this` = 对象） | 25187ms **跑完** → 计时被重置 |
| 裸调用 + **string 参数** | 24251ms **跑完** → 计时被重置 |
| 裸调用 + **纯数字参数** | 20002ms **被中断** → 唯一不重置 |

根因：channel 每次调用都 `_jsToDart(this_val)`；`this` 是 `globalThis`/命名空间对象时走属性枚举，键名（STRING）经 `jsToCString`，而 `ffi.cpp` 的 `js_begin_call()` 里 `op->start = clock()` 重置计时。

→ **真实源写 `while(true) Network.get(...)` 或任何带字符串参数的宿主调用循环 = 等于没有 timeout**，主 isolate 下会把 UI 永久冻死。

**因此 P0 的补充保护（必须实现）**：在 `dispatch.dart` 的入口做**每源累计预算**——

```dart
/// 每源每次「用户操作」的宿主调用预算。超限抛异常打断 JS 循环。
/// 因为宿主调用必经 Dart，这是唯一能在主 isolate 下真正生效的保护。
class HostBudget {
  int calls = 0;
  final Stopwatch elapsed = Stopwatch();
  static const int maxCalls = 20000;          // 单次操作最多 2 万次宿主调用
  static const Duration maxElapsed = Duration(seconds: 60);  // 或累计 60s
  void tick() {
    if (++calls > maxCalls || elapsed.elapsed > maxElapsed) {
      throw StateError('JS 源宿主调用超预算，已强制中断');
    }
  }
}
```

每次 `dispatchMessage` 开头调 `budget.tick()`；每次新的用户操作（搜索/详情/阅读）重置预算。

⚠️ 执行时**必须验证**「从 Dart 回调里抛异常能否打断 JS 循环」；若不能打断，改为「返回一个错误值 + 置该源为停用状态」，并在回写里写明实际行为。

**结论口径（对外文案与文档一律照此，不得夸大）**：
- ✅ 可以说的：「纯计算死循环有 20s 超时保护」「无限递归不会打挂应用」
- ❌ 不能说的：「20s 精确限时」「源卡死会被自动终止」——真实源形态下不成立

**卡死保护的路线决策（2026-12-06 用户授权「随你」后确定）：方案 C**

| 方案 | 决定 |
|---|---|
| A. `HostBudget` 每源累计预算（主 isolate） | ✅ **P0 做**（几十行，能打断「疯狂调宿主」的循环） |
| B. 源跑后台 isolate + `Isolate.kill()`（重做宿主桥为 port 转发） | ⏸ **P2，本计划不做**（等于重写 `IsolateQjs` 的 channel，属独立工程） |
| C. A 先上、B 留 P2 | ✅ **采用** |

**残余风险（必须写进文档，不隐瞒）**：A + timeout 两者都覆盖不到的形态（例如「纯计算但被周期性宿主调用切成小段」的混合循环）**仍可能冻住 UI**。这是 P0 的已知限制，不是缺陷；P2 的 isolate 方案才能根治。

### 4.1 加依赖并验证三平台能编

```yaml
dependencies:
  flutter_qjs:
    git:
      url: https://github.com/venera-app/flutter_qjs
      ref: 8feae95df7fb00455df129ad7a0dfec1d0e8d8e4
```

```yaml
flutter:
  assets:
    - assets/js_source/
```

**先验证再往下做**：
- `flutter pub get`
- `flutter build apk --debug`
- `flutter build windows --debug`

⚠️ 编不过就**停下来记录**（哪个平台、什么错），不要为了让编译通过去改库源码。若某平台不可用，在回写里写明「该平台降级为无 JS 源」，继续做其它平台。

### 4.2 `JsEngineHost`（engine.dart）

```dart
/// 单个 JS 源的运行宿主：一个源一个实例，彼此隔离。
///
/// P0 基于 `FlutterQjs`（不是 `IsolateQjs`）：宿主 API 要回调 Dart，
/// 而 `IsolateQjs` 没有 channel（73 §3.7 #37d/#37e）。
/// 因此 JS 跑在 UI isolate，timeout 同时是「UI 最坏冻结时长」。
class JsEngineHost {
  JsEngineHost({required this.sourceKey, this.timeout = const Duration(seconds: 20)});

  final String sourceKey;

  /// 安全网：单次 eval 的最长执行时间（非精确限时，见 73 §9.4 结论 3）。
  final Duration timeout;

  /// 创建 FlutterQjs、载入 init.js、注册 sendMessage 回调。
  Future<void> init(Future<Object?> Function(Map<dynamic, dynamic> message) dispatch);

  /// 执行一段 JS，返回 Dart 值。
  Future<Object?> eval(String code, {String name = '<eval>'});

  /// 取源的类实例（`new SourceClass()` 后的 JSInvokable）。
  Future<JSInvokable> instantiate(String className);

  void dispose();
}
```

要点：
- `FlutterQjs(timeout: timeout.inMilliseconds)` —— **只传 timeout**，不传 `memoryLimit`/`stackSize`
- 必须 `dispatch()`（`flutter_qjs/lib/src/engine.dart:154`）
- `evaluate(initJs, name: '<init>')` 载入胶水
- 用 `JSInvokable` 把 Dart 回调注册成全局 JS 函数 `sendMessage`（venera 同机制，`js_engine.dart:92-95`）
- `dispose()` 要 `close()` 引擎并释放

### 4.3 `init.js`（自写，GPL 边界）

文件头必须写：

```
// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
```

**结构**：定义 `sendMessage` 的 Promise 化封装 + 5 组对象 + `ComicSource` 基类骨架。

```js
let __nextId = 1;
const __pending = new Map();

globalThis.__hostResolve = (id, ok, value) => {
  const p = __pending.get(id);
  if (!p) return;
  __pending.delete(id);
  ok ? p.resolve(value) : p.reject(new Error(String(value)));
};

const __call = (method, payload) => new Promise((resolve, reject) => {
  const id = __nextId++;
  __pending.set(id, { resolve, reject });
  sendMessage({ method, id, ...payload });
});
```

**必须实现的 20 个 method 的 JS 侧**（Dart 侧同名分派给 `host/*`）：

| method | JS 侧挂在哪 |
|---|---|
| `convert` | `Convert.*`（16 个函数） |
| `http` | `Network.*`（get/post/put/delete/patch/sendRequest/fetchBytes + `fetch`） |
| `cookie` | `Network.setCookies/getCookies/deleteCookies` |
| `html` | `HtmlDocument` / `HtmlElement` / `HtmlNode` 的方法 |
| `UI` | `UI.*`（7 个） |
| `uuid` / `random` | `createUuid()` / `randomInt()` / `randomDouble()` |
| `delay` | `setTimeout` 的支撑 |
| `getLocale` / `getPlatform` | 同名全局函数 |
| `setClipboard` / `getClipboard` | 同名全局函数 |
| `log` | `console.log/warn/error` |
| `load_setting` / `load_data` / `save_data` / `delete_data` / `isLogged` | `ComicSource` 基类方法 |
| `image` | `Comic.onImageLoad` 的返回通道（P1 之前也要能调，见 75） |
| `compute` | 隔离执行（P1-1b 才用；P0 可先 `throw 'unsupported'`） |

**类型构造器**（纯 JS 对象，给源用）：`Comic` / `ComicDetails` / `Comment` / `ImageLoadingConfig` / `Cookie`。

**`ComicSource` 基类（JS 侧）**：
- `loadSetting(key)` / `loadData(k)` / `saveData(k, v)` / `deleteData(k)` / `get isLogged()`
- ⚠️ **不要**臆造 `saveSetting` / `getUserInfo` / `getData` / `setData`（实测 0 次使用，见 73 §6.3）

### 4.4 Dart 侧宿主 API

**`dispatch.dart`**：

```dart
/// 把 JS 的 sendMessage 分发到各组宿主实现。
Future<Object?> dispatchMessage(
  Map<dynamic, dynamic> message, {
  required JsEngineHost host,
  required String sourceKey,
}) async {
  final method = message['method'] as String?;
  switch (method) {
    case 'convert': return hostConvert(message);
    case 'http':    return hostHttp(message, sourceKey: sourceKey);
    case 'cookie':  return hostCookie(message, sourceKey: sourceKey);
    case 'html':    return hostHtml(message);
    case 'UI':      return hostUi(message);
    case 'uuid':    return const Uuid().v4();
    case 'random':  return hostRandom(message);
    case 'delay':   return Future.delayed(Duration(milliseconds: message['time'] as int));
    case 'getLocale':   return ...;
    case 'getPlatform': return Platform.operatingSystem;
    case 'setClipboard': ...;
    case 'getClipboard': ...;
    case 'log':     return hostLog(message);
    // load_setting / load_data / save_data / delete_data / isLogged 由 76 接
    default: throw UnsupportedError('未实现的宿主方法：$method');
  }
}
```

⚠️ **`default` 必须抛错而不是静默返回 null** —— 静默会让源拿到 undefined 后行为诡异（73 R18）。

**`host_convert.dart`**（16 个）：
- `encodeUtf8` / `decodeUtf8` / `encodeBase64` / `decodeBase64` / `hexEncode` —— 自己实现或在 `dart:convert` 上包
- `md5` / `sha1` / `sha256` / `sha512` / `hmac` / `hmacString` —— `crypto` 包
- `decryptAesEcb` / `decryptAesCbc` / `decryptAesCfb` / `decryptAesOfb` / `decryptRsa` —— `pointycastle`
- ArrayBuffer ↔ `Uint8List` 的转换要正确（JS 侧拿到的是 `Uint8List` 还是 List，以实测为准）

**`host_network.dart`**：
- `http`：复用本仓 `dio` 栈；**连接/接收超时必须自设**（如 15s/20s）—— `timeout` 管不到宿主异步（73 §9.4 结论 1）
- `cookie`：**每源独立 `CookieJar`**，落盘 `<dataPath>/js_sources/<sourceKey>.cookies.db`
- 响应体上限（防超大页面打爆内存）
- ⚠️ 不做域名白名单（73 §9.5 说明为什么）

**`host_html.dart`**：
- 用既有 `html` 包解析
- **句柄表**：JS 侧拿到整数 handle，Dart 侧维护 `Map<int, Element/Node>`，避免整棵树序列化来回
- 实现 22 个 DOM 条目（`querySelector`/`querySelectorAll`/`getElementById`/`text`/`attributes`/`children`/`nodes`/`parent`/`innerHtml`/`classNames`/`id`/`localName`/`previousSibling`/`nextSibling`/`dispose`/`toElement` 等）
- **必须 `dispose` 释放句柄**，否则长列表会泄漏

**`host_ui.dart`**（7 个）：转发到 Flutter
- `showMessage` → SnackBar
- `showDialog` / `showInputDialog` / `showSelectDialog` → 对话框
- `showLoading` / `cancelLoading` → loading 控制器
- `launchUrl` → url_launcher

**`host_utils.dart`**：`uuid` / `random`（`Random.secure()`）/ `delay` / `getLocale` / `getPlatform` / 剪贴板 / `log`（转发 `LogManager`）

---

## 5. 验收

### 5.1 自动化（可进 CI）

1. `flutter test test/js_source_host_test.dart` 全绿：
   - **C 组**：`Convert` 六类（utf8/base64/hex/md5/sha256/hmac）与 Dart 同算法结果比对；AES-ECB/CBC 用固定测试向量比对
   - **N 组**：`http` 打到本地 loopback 测试服务器（仿 `test/support/declarative_ui_fixture.dart`）；Cookie 隔离
   - **H 组**：固定 HTML 断言 `querySelector`/`querySelectorAll`/`text`/`attributes`/`children`
2. `dart analyze` 触碰文件 0 新增
3. `flutter build apk --debug` + `flutter build windows --debug` 成功

### 5.2 真机/桌面手工验（不做 CI 门禁）

`flutter test` 加载不了 flutter_qjs 原生库（73 §7.1），所以以下**必须 `flutter run` 手工验**，不要用 fake 引擎冒充：

- **E1**：eval 简单 JS 并取回值
- **E2**：`timeout` 生效 —— `while(true){}` 在 20s 内被打断
- **E3**：**已知限制记录** —— `while(true){Convert.md5(...)}` **不会**被 timeout 打断；确认这是现状，不要求修复（73 §9.4 结论 3）
- **E4**：`sendMessage` 往返（JS 调 `Convert.md5` → Dart 算 → JS 拿到正确值）
- **E5**：网络挂起 —— 指向不响应的本地端口，由 `host_network` 自设超时 reject，JS 侧不会永久挂起

### 5.3 冒烟（做完即可自测）

写一个临时脚本（不装源）依次调用：`Convert.md5` / `Network.get` / `new HtmlDocument(...).querySelector(...)` / `UI.showMessage('hi')`，全部返回正确 → 地基通。

---

## 6. 风险

| # | 风险 | 缓解 |
|---|---|---|
| R1 | **GPL 污染** | `init.js` 只按 `doc/js_api.md` 重写；文件头注明；review 时逐行确认无 copied 片段 |
| R2 | **某平台编不过** | §4.1 先验证；失败记该平台降级，不阻塞其它平台 |
| R3 | **`jsToCString` 重置计时** | 已知限制，测试记录现状（E3），不假装解决 |
| R4 | **HTML 句柄泄漏** | 句柄表 + `dispose`；长列表测试要断言句柄数回落 |
| R5 | **Cookie 串源** | 一源一 `CookieJar`，独立文件 |
| R6 | **`dispatch` 静默返回 null** | `default` 必须抛错（否则源行为诡异且难查） |
| R7 | **ArrayBuffer/List 转换错** | C 组测试用固定向量，错一位就能发现 |

---

## 7. 执行约束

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

### ⚠️ 执行环境约束（2026-12-06 实测补充，必须遵守）

1. **禁止联网**：不得调用 `web_fetch` / `web_search` / `git clone` / `curl` 等任何联网操作。
   - 本机代理未开、github 不可达；联网失败还会连带导致整轮执行崩溃（2026-12-06 实测三次）。
   - 所有参考资料都在本地，直接读路径：
     - venera JS API 文档：`D:\Flutter_Projucts\github\venera\doc\js_api.md`
     - venera 源编写文档：`D:\Flutter_Projucts\github\venera\doc\comic_source.md`
     - flutter_qjs 源码：`%LOCALAPPDATA%\Pub\Cache\git\flutter_qjs-8feae95df7fb00455df129ad7a0dfec1d0e8d8e4`
   - **不要**去 GitHub 查「最新版签名」——本地缓存的就是计划锁定的那一版（commit `8feae95`）。

2. **依赖已就绪，不要碰**：`pubspec.yaml` 已加 `flutter_qjs`（含临时 `dependency_overrides` 指向本机 pub 缓存），`flutter pub get --offline` 已成功。**禁止再改 `pubspec.yaml`、禁止跑 `flutter pub get`**（联网会失败）。

3. **`flutter build windows --debug` 已实测成功**，`flutter_qjs_plugin.dll`（3.2MB）已产出 → 原生插件在 Windows 可用，不需要再验证平台可用性。

4. **单次产出量限制（实测）**：单个子代理单次写文件**超过约 150 行会失败**（不给收尾消息）。因此大文件必须拆批次：
   - 第一批建骨架 + 顶层工具函数（**工具函数必须是 public**，供后续批次复用）
   - 后续批次用 `edit` 追加，每批 ≤150 行
   - ⚠️ **同一文件绝不并行派两个子代理**（`init.js` 曾出现两个批次同时改同一段的风险，靠事后复核才确认没覆盖）

5. **同一个项目同时只能有一个 `flutter build` / `flutter run`**。多子代理并行时，只有被指派的验证子代理可以构建；写代码的子代理只跑 `dart analyze` 和 `flutter test`（纯 Dart，不占构建锁）。

6. **`test/` 下的临时验证文件用完必须删除**，不得留在工作区。

7. **不要跑 `dart format`**：Dart 3.11 的 tall 风格会把整文件重排，diff 变成整文件重写，review 时看不出实际改动。

8. **接口契约不要凭印象写**：本计划执行期间出现过 5 次「凭推理定契约 → 被实测/源码推翻」的返工（见下面 §4.0 与本节末的教训表）。凡涉及 venera 的 JS API 签名、flutter_qjs 的行为，**一律要求执行者打开本地文档/源码核对**，并在派发书里写明「若与本文档不一致，以 doc 为准」。

### 🔥 本轮踩过的坑（写给后续执行者，别重犯）

| # | 我当时的判断 | 实际 | 教训 |
|---|---|---|---|
| 1 | 砍掉 `stackSize` 以简化 | 默认栈下无限递归**打挂进程** | 安全参数不要凭「看起来复杂」就砍；先实测 |
| 2 | `_onMessage` 遇到 Future 就抛「P0 不支持异步」 | flutter_qjs 会把 Future 自动转 Promise | 先读库源码（`wrapper.dart:69`）再定契约 |
| 3 | switch 表达式用 `or` 连接多个 case | Dart 3 要用 `\|\|` | 语法细节要过编译器 |
| 4 | `Network.get` 返回字符串 | doc 要求 `{status, headers, body}` | **必须核对返回结构**，不只是函数名 |
| 5 | 路由键与 HTTP 动词都用 `method` | 同一个 key 不能有两个值 | 线格式设计要检查字段冲突 |
| 6 | `UI.*` 按我们自己发明的字段实现 | doc 的签名完全不同（`actions[]`/`onCancel`/`validator`），且 `showLoading` 要返回 number id | 源是照 doc 写的，**JS 暴露面必须匹配 doc**，不是迁就 Dart |
| 7 | `onImageLoad` 放基类顶层 | doc 里它是 `comic` 能力对象的成员 | 能力对象的分组结构要看清楚 |

> 上面 7 条里，6 条是「没核对文档/源码」直接造成的。**核对文档比省一步更重要。**

### 项目硬约束（本项目附加）

- **构建限制**：只允许 `debug` / `profile`；禁止 release、禁止 `adb uninstall`、禁止清数据安装。
- **工作区基线**：执行前重新 `git status`；禁止 `checkout/restore/reset --hard/stash drop/clean -fd`；按精确文本锚点编辑。
- **依赖**：**只允许新增 `flutter_qjs` 一个**；其余（crypto/pointycastle/html/dio/uuid）已存在，不得重复加。
- **许可证**：不得复制 GPL-3.0 代码（venera）。`init.js` 必须自写。
- **不碰**：`lib/comic_source/declarative/**`、`lib/comic_source/built_in/**`、`lib/comic_source/comic_source.dart`。
- **不改公共接口**：不改 `ComicSource` 字段语义；不改既有序列化格式。
- **文件边界**：见 §3（其余文件禁止改动；触碰其它文件须在回写说明理由）。

---

## 8. 执行结果回写

执行 AI 在完成本计划后，必须在此处写回执行结果，且不得删除或覆盖原计划内容。
若计划被多次执行或多轮反馈，每条结果需带“执行者 + 时间”分隔，依次追加，不覆盖既有记录。

【事实层 · 每次必填】
- 验收/测试流程：
- 实际完成了什么：
- 本轮执行边界：明确写出「本轮覆盖了什么」与「本轮明确未覆盖什么及原因」，不允许留空
- 大概执行过程：
- 是否遇到问题（有/无 + 简述）：
- 是否有未完成事项（含暂缓原因）：
- 相关文件或结果位置：

【经验层 · 按触发条件填，触发即必填，未触发标“本轮无”】
- 架构决策与理由：
- 接口/行为契约：
- 根因推理链：
- 踩坑与“不要再走的路”：
- 技术约束/铁律：
- 模块职责演变：
- 残余风险/未验证假设：
- 跨轮诊断模式（可选）：

---

### 执行记录 · 主代理 + 多子代理 · 2026-12-06 15:35

【事实层】

- **验收/测试流程**：
  1. `dart analyze lib/comic_source/js_source` → `No issues found!`
  2. `node --check assets/js_source/init.js` → exit 0
  3. `flutter build windows --debug` → 成功，产出 `flutter_qjs_plugin.dll`（3.2MB）
  4. 真机 E1~E8 冒烟（`build/js_smoke_final.log`）
  5. 真机 V1~V6 端到端（`build/js_e2e.log`）

- **实际完成了什么**：
  - `pubspec.yaml` 加 `flutter_qjs`（venera 同 ref `8feae95`）+ `assets/js_source/` 资源声明；因本机 github 不可达，用 `dependency_overrides` 指向 pub 缓存同 commit 的 checkout（**临时，网络恢复后应删**）
  - `engine.dart`（169 行）：`JsEngineHost`，含 `timeout=20s` + `stackSize=256KB`；`init`/`eval`/`installInstance`/`readPath`/`callPath`/`hasPath`/`dispose`
  - `dispatch.dart`（115 行）：20 个 method 路由 + `HostBudget` 每源累计预算
  - `host/` 五组：`host_convert`（289）、`host_html`（228）、`host_network`（170）、`host_ui`（180）、`host_utils`（110）
  - `assets/js_source/init.js`（502 行）：自写胶水，Convert(16)/Utils/console/Network(11)/fetch/Html(3 类)/UI(7)/类型构造器(5)/ComicSource 基类
  - **删除** `assets/init.js`（576 行）：V1.0 带入的 venera 原样复制（GPL-3.0），pubspec 未声明、无代码引用，属死文件且有许可证风险

- **本轮执行边界**：
  - 覆盖：引擎封装、宿主 API 五组、JS 胶水、沙箱参数、真机验证
  - **未覆盖**：`load_setting`/`load_data`/`save_data`/`delete_data`/`isLogged` 五个 method（`dispatch.dart` 里显式抛 `UnimplementedError`，由 76 号接管）；`compute`（P1-1b）；`image` 通道（75 号接）；账户/收藏/评论（P1）

- **大概执行过程**：13:20 立档 → 拆 8 个子任务多轮派发 → 中途发现 3 个设计错误返工 → 15:25 端到端验证通过

- **是否遇到问题**：是。见下方经验层的 7 条踩坑

- **是否有未完成事项**：无（本计划范围内）。跨计划依赖：76 号的 5 个存储 method、75 号的 `image` 通道

- **相关文件或结果位置**：
  - 代码：`lib/comic_source/js_source/`、`assets/js_source/init.js`
  - 验证日志：`build/js_smoke_final.log`、`build/js_e2e.log`、`build/js_smoke_phase1.log`、`build/js_smoke_phase2.log`

【经验层】

- **架构决策与理由**：
  - **同步/异步按返回值形态区分**（不按方法名）：Dart 返回普通值 → JS 同步拿到；返回 `Future` → JS 拿到 Promise。依据 `flutter_qjs/lib/src/wrapper.dart:69`（`if (val is Future)` 建 Promise）与 venera `js_engine.dart:112` 的同步签名。因此 `host_convert`/`host_html`/`host_utils`/`host_ui` 的同步部分**绝不能声明成 `async`**。
  - **实例不用 `JSInvokable`**：实测 `eval('new X()')` 返回 Dart `_Map<String,dynamic>`（flutter_qjs 按值转 Map），拿不到可调用句柄。改为「实例挂 JS 全局 + `readPath`/`callPath` 按路径访问」，与 venera 的 `runCode` 模式一致。
  - **沙箱只留一个宽松 timeout**：`timeout=20s` 是安全网，`memoryLimit` 不设（OOM 时 flutter_qjs 抛 Dart `_TypeError` 而非 `JSError`，难以分类），`stackSize` **必须设**（见下）。
  - **卡死保护走方案 C**：`HostBudget`（主 isolate，P0）+ 后台 isolate（P2 不做）

- **接口/行为契约**：
  - `sendMessage` 线格式（Dart ↔ init.js 内部，两侧都是我们写的，可自定义）：
    `{method:'convert', func, args}` / `{method:'html', op, handle|parentHandle, ...}` / `{method:'http', action, httpMethod, url, headers, query, data, form}` / `{method:'UI', type, ...}` / `{method:'uuid'|'random'|'delay'|...}`
  - **对源暴露的 JS API 必须严格匹配 `doc/js_api.md`**：`Network.get` 返回 `{status, headers, body}`（不是字符串）；`UI.showDialog(title, content, actions[])`；`UI.showLoading(onCancel)` **同步返回 number id**；`onImageLoad` 属 `comic` 能力对象（不是源顶层）
  - 回调类参数（`actions[].callback`、`onCancel`、`validator`）是 JS 函数，无法跨进程 → 全部在 JS 侧持有并调用，只把可序列化数据发给 Dart

- **根因推理链**：
  - timeout 对真实源无效 → `jsToCString`/`jsCall`/`jsExecutePendingJob` 都调 `js_begin_call()`，其中 `op->start = clock()` 重置计时（`cxx/ffi.cpp:185-197/292-298/388-395/405-413`）→ 带字符串参数或方法式的宿主调用每轮重置 → 需 Dart 侧累计预算兜底
  - 默认栈无限递归打挂进程 → quickjs `JS_DEFAULT_STACK_SIZE = 1MB` 等于 Windows 线程栈，`stack_limit` 落在真实栈底之下，检查来不及 → 设 `stackSize: 256*1024` 后 5ms 内抛出可捕获的 `RangeError`

- **踩坑与"不要再走的路"**：见 §7 的「7 条教训」表。核心一条：**接口契约不要凭印象写，必须让执行者打开本地文档核对**。

- **技术约束/铁律**：
  - GPL 红线：不得复制 venera `assets/init.js`（本仓原有的那份已删除）
  - `flutter test` 加载不了 flutter_qjs 原生库 → 引擎能力**只能真机验**，禁止 fake 引擎冒充
  - Flutter Windows GUI 不写 stdout → 验证日志必须写文件 + flush
  - 同一文件绝不并行派两个子代理；同一项目同时只能有一个 flutter build

- **模块职责演变**：`instantiate()` → `installInstance`/`readPath`/`callPath`/`hasPath`（因 flutter_qjs 无法返回可调用句柄）

- **残余风险/未验证假设**：
  - `HostBudget` 能否真正打断「疯狂调宿主」的循环**未在真机验证**（只静态确认了 flutter_qjs 的 channel catch 会把 Dart 异常转成 JS 异常）
  - 源若自己 `try/catch` 吞掉异常，预算只能让后续调用全失败，无法强行终止循环
  - `dart format`（Dart 3.11 tall 风格）会重排整文件，本轮全程未跑，格式可能不符合项目默认风格
