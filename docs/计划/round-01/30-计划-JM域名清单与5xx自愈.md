状态: 部分完成（P0 已落地并通过自动化；P1/P2 未做；真机未验。执行者：exec-jm30，2026-11-29）
创建时间: 2026-11-29 11:12
最后修改时间: 2026-11-29 15:05
来源/作者: 主代理（lead）
关联计划: 调研依据 `docs/调研/JM-500-502/`（01 日志统计、02 本地实现、03 外部对比、07 时间线）

# 30 · JM 域名清单与 5xx 自愈

涵盖: JM（18comic）在线源的 API 域名清单内置值过时、首次使用 404、上游清单拉取链路（含 BOM）、500/502/503 等 5xx 无重试/无换域、故障切换与版本号指纹过时。
状态: 持续中

## 0. 结论摘要

1. **要做什么**：让 JM 在线源在「首次使用 / 内置域名失效 / 上游 5xx」三种情况下能自动恢复，不再要求用户手动点「自动更新」。
2. **不做什么**：不改 API 路径/加密/header 协议（实测不过时）；不改全局 `app_dio.dart` 适配器行为（会影响其他源）；不引入新依赖；不做 release 构建、不卸载、不动其他源网络层。
3. **依赖**：无前置计划；本计划落地后需真机验证（用户）。
4. **验收口径**：定向单元测试覆盖「5xx 重试+换域」「选域失败回退」「默认清单/BOM 清洗」；`flutter analyze` 触碰文件 0 新增；真机首次使用不再需手动更新（用户验，未验则状态为部分完成）。

## 1. 任务目标

JM 在线源的域名获取与故障切换链路达到：
- 首次安装/清数据后，不手动点「自动更新」也能拿到当前有效域名；
- 内置默认清单不再指向已失效域名；
- 上游返回 500/502/503/504/520/524 时有受限的重试与跨域切换能力，而不是一次失败直接抛给用户；
- 上游加密清单带 UTF-8 BOM 时能正确解码。

## 2. 当前理解的用户意图

用户原话：
> 「JM 经常性500或502等等一系列500系的报错，但重试（有时候是好多次勉强成功一次）可以。换节点可解决，或是在负载少的时段不会这样，先拉取昨天和今天的日志就截图里的全部，然后去github调查一下本项目的请求方式是否已经过时。」
> 「可是一般不是先更新然后在...？那我们内置的先更新一次吧，不然老是404，还有原项目会在什么时候自动更新一次？」
> 「我知道，但是第一次使用的时候jm老是404.得去手动更新一次」
> 「然后500系问题是最近的，也需要继续调研」

提炼：
- 用户要的是「第一次使用别再 404、别再逼我手动更新」+「5xx 时能自动恢复而不是靠我反复重试」。
- 用户误以为原项目是「404 自动更新」；实测原项目没有该机制（只有登录时选域 + 设置页手动更新），本项目已有 404 自愈但仍不覆盖首次使用与 5xx。
- 用户已明确解禁修改，要求按项目计划手册立项，并把调研发现的问题都追加到本主题。

## 3. 事实基线（调研已核实）

### 3.1 代码事实（`docs/调研/JM-500-502/02`）

| # | 事实 | 位置 |
|---|---|---|
| F1 | 内置 fallback 4 域名：`www.cdntwice.org,www.cdnsha.org,www.cdnaspa.cc,www.cdnntr.cc` | `lib/network/jm_network/jm_network.dart:96-105`；`lib/base.dart:142` |
| F2 | 上游清单从 bytepluses TOS 拉密文，AES-256-ECB 解密（key=UTF8(md5hex(secret)) 32B）取 `json['Server']` 前 4 | `jm_network.dart:37-68`、`:159-188` |
| F3 | 选域判据：并发 `POST https://<domain>/login`，**仅 401** 记为可用；采不到则返回 null（保留旧索引） | `jm_network.dart:138-156` |
| F4 | 启动预热只做 `selectDomain()`（不拉新清单），随后若已登录则重登 | `jm_network.dart:298-341`、`main.dart:219` |
| F5 | 拉新清单只在「404 且 settings[15]=='1' 且非登录错误且本 session 未自愈过」时触发 | `jm_network.dart:391-412` |
| F6 | 5xx 零重试、零换域：`validateStatus = i<500` → dio 抛 `badResponse` → 直接 `Res.error` | `jm_network.dart:369-370`、`:434-436` |
| F7 | `RetryHttpClientAdapter` 的 5xx/429 分支在 IO 适配器层，状态码校验在 dio 层 → **5xx 不可达** | `lib/network/app_dio.dart:171-220` |
| F8 | 版本号默认 `2.0.11`；`X-Requested-With` = `com.example.app` | `jm_headers.dart:14`、`:13`/`:37` |
| F9 | `_tryFetchAndDecrypt` 直接 `base64Decode`，**不剥 BOM**；Dart 实测 `base64Decode('\uFEFF...')` 抛 `FormatException: Invalid character (at character 1)` | `jm_network.dart:170-173`；`jm_headers.dart:72-88` |

### 3.2 实测事实（`docs/调研/JM-500-502/03`）

| # | 事实 | 证据 |
|---|---|---|
| E1 | 内置 4 域名全部失效：2 个 Cloudflare 403、2 个变「域名出售」停放页；`/login` 全 404/TLS 失败 | 2026-11-29 11:00 直连实测 |
| E2 | 上游当前清单（已解密）：`www.cdnbtd.cc / www.cdnutc.cc / www.cdngwc.net / www.cdngwc.club`，`jm3_Server` 另含 `www.cdnutc.me` | TOS `newsvr-2025.txt` 431B（含 BOM），解密成功 |
| E3 | API 协议不过时：`/latest`、`/setting`、`/album`、`/categories`、`/search` 用项目同套 header+token 全 200，密文可用 `md5(ts+185Hcomic3PAPP7R)` 解出合法 JSON；`/login` 401 | 2026-11-29 |
| E4 | 5xx 按域分化：`cdnbtd.cc` 的 `/login`、`/version.json`、`/chapter`、`/album`、`/setting` 全部 503（CF Service Unavailable）；`cdngwc.club` `/login` 500；`cdnutc.cc`/`cdngwc.net` 正常 | 2026-11-29 |
| E5 | 站点当前 App 版本 `2.1.14`，项目写死 `2.0.11` | `version.json` 实测 |
| E6 | 开源对照 jmcomic v2.7.12：5 次重试、每次换失败计数最低域、403/500/520/524 归可重试 | GitHub 抽查 |
| E7 | 本项目 GitHub 远端 `main=fec5c5c` 是本地祖先，远端 JM 代码更旧，无 5xx 修复可抄 | `git ls-remote` + API |

### 3.3 日志事实（`docs/调研/JM-500-502/01`）

- 17 文件 / 1998 条 / 3039 行；覆盖 11.34h（24%），**只能说明发生了什么，不能算发生率**。
- JM 请求记录 141 条全为失败：**5xx 43 次**（500×33、502×5、503×5），4xx 63（401×55 多为启动空凭据探测）、网络层 35。
- `/chapter` 10/10 全 500；`/album` 9/11；图片域 `jmapiproxy3.cc` 15 次超时。
- 6/6 受 5xx 影响的下载任务最终成功：重试来自 `OnlineDownload` 章节层（4 次快试 + 120s 后第 5 次），**不是** Dio。
- 日志无「节点/VPN/代理/出口 IP」记录；`tryFetchAndDecrypt`/「域名更新」命中 0，与 F5 一致。

### 3.4 实测：协议层不过时（主代理 2026-11-29）

| 变量 | 取值 | `www.cdnutc.cc/setting` |
|---|---|---|
| `tokenparam` 版本 | 2.0.11 / 2.1.14 / 1.0.0 | 全 200 |
| `X-Requested-With` | `com.example.app` / `com.JMComic3.app` / 空 | 全 200 |

→ 版本号与包名**不影响可用性**，不是 5xx 原因，也不列入 P0。

### 3.5 时间线（详见 `docs/调研/JM-500-502/07`）

- 两包 47 个日志 / 44 有效会话 / 8578 条；JM 5xx 共 123 次（探针 32 + 业务 91），非 JM 主机 5xx = 0。
- 「最近才出现」**不成立**：旧包 11-15 已有 500，11-24 15 次、11-25 31 次；11-29 01 只是最近一次密集。
- 业务 5xx 的 **92.3%（84/91）落在 23:00–02:59**；`cf-ray` 见 AMS/SIN/NRT/LAX；用户口述「开节点 500、白天直连正常」→ 环境层（出口节点）证据，未达 A 级。
- git：`jm_network.dart` 自 2026-10-15 未改，11-17/11-19 提交未触及该目录 → **本项目代码不是 5xx 起点**。

## 4. 执行范围

### P0-1 内置默认清单更新
- 把 `settings[85]` 默认值（`lib/base.dart:142`）与 `JmNetwork._domains` 的 fallback（`jm_network.dart:96-105`）统一改为当前官方清单：`www.cdnbtd.cc,www.cdnutc.cc,www.cdngwc.net,www.cdngwc.club`。
- 注意：`base.dart` 是位置寻址 settings 默认列表，只改默认值，**不得**改动索引/顺序；已有用户 `settings[85]` 非空时不受影响。
- 建议把该清单提为单一常量（如 `kDefaultJmApiDomains`），两处引用同一来源，避免再次漂移。

### P0-2 5xx 重试与跨域切换（按 JM 隔离）
- **落点（06 M3 修正）**：`JmNetwork._get` / `_post` 的 `DioException` 分支（`jm_network.dart:434-436,501-503`），**不是** `app_dio` 的 `RetryHttpClientAdapter`——`logDio()` 每次新建 adapter（`app_dio.dart:231-235`），只有 `sharedDownloadDio()` 共享；改 `logDio` 级配置才会影响全部源。本计划两处都不改。
  - 可重试状态码：500/502/503/504/520/521/522/524（至少 500/502/503/504/520/524）；401/403/404 保持现有语义（401 重登、404 自愈）。
  - 次数：3–5 次（建议 4 次）；退避：0.5s / 1s / 2s + 抖动；不得无限重试。
  - 每次重试前切到下一个候选域名（直接对 `_domains` 轮转，不要求探测 401），并记录日志（`LogLevel.warning`，含原状态码、域名、重试序号）。
  - **必须排除登录与探测路径（06 M3）**：`login()` / `reLoginFromStored()`（`:512-542`）与 `_probeDomains`（`:138-156`，4 域并发 `POST /login`）不得进入重试链，否则放大为 N× 登录请求，反而更像异常流量。
  - 重试耗尽后的错误文案必须包含「已重试 N 次 / 域名」便于用户与日志排查。
  - 避免放大服务端压力：并发/批量场景要有节流（沿用现有下载层重试节奏，不额外放大并发）。

> **执行口径变更（2026-11-29 追加，不改原文）**：P0-2 落地时收窄为**只对读请求 `_get` 生效**，`_post` 不做 5xx 自动重试（`_post` 保持原有 401 重登 / 200 静默降级语义）。
> 原因：① JM 的 POST 多为非幂等（`/favorite`、`/like` 是 toggle，`/comment` 重复即多发），5xx 可能发生在服务端**已执行之后**，盲目重试会造成收藏反向、评论/点赞重复等数据错误；② 既有 `test/round19_feedback_six_sources_workflow_test.dart` 用 HTTP 500 表达业务失败，说明 JM 侧也可能用 5xx 表达业务错误；③ 用户现象与日志集中在 `/chapter`、`/album` 等读请求。
> 影响：**「`_post` 5xx 自动恢复」列为明确边界/后续项**（需先解决幂等键/去重，或让服务端提供可安全重放的接口），本轮不承诺。

### P0-3 选域失败回退 + 拉清单链路修复
- `selectDomain()`（`jm_network.dart:127-136`）返回 `Future<void>`，判空的是内部 `_probeDomains`（`:138-156`）；在其返回 null 时：
  1. 调用 `prepareApiDomainUpdate(refreshVersion: false)` 拉官方清单并保存（`{85,17}`）；
  2. **注意二次放大（06 M3）**：`prepareApiDomainUpdate` 内部还会再 `_probeDomains` 一次（`:224-227`）；设计上应让「拉清单」与「再探测」二选一，或复用新清单探测结果，避免重复 4 域并发登录探测。
  3. 用新清单再探测一次；仍失败则保留旧值并记 warning，不抛异常。
- **`settings[15] != '1'` 分支（06 M3）**：`selectDomain` 在关闭自动选域时直接 return（`:127-128`）；「首次使用自动拉清单」不得依赖该开关，新装/清数据用户即使关过自动选域也要能拿到可用清单。
- **写入优先级（06 M3）**：自动写 `settings[85]` 与 `settings[86]` 前必须判断「用户是否手填过域名/手选过图片分流」——`settings[85]` 可被设置页手填（`comic_sources_settings.dart:253-287`、`download_settings.dart:295-333`），`settings[86]` 受 `settings[37]` 分流约束。规则：**用户手填/手选优先，自动更新只写「未手工设置」的槽位，并记录来源以便回滚**；不得静默覆盖用户选择。
- `_tryFetchAndDecrypt`（`:159-188`）在 `base64Decode` 前清洗输入：去除 UTF-8 BOM（`\uFEFF`）与所有空白字符；清洗后仍失败则按现有 warning 返回空列表。
- 404 自愈链（`:391-412`）保持不变；首次使用（`settings[85]` 为空或等于旧内置常量）纳入启动预热：`warmUpOnStartup` 里若命中则先 `prepareApiDomainUpdate` 再 `selectDomain`。

> **执行口径补充（2026-11-29 追加，不改原文）**：
> - settings 索引已冻结、不能新增"来源槽"，用户手填保护用三重判定：当前值 ∈ {空, 新内置常量, 旧内置常量}，或等于本应用上次自动写入的值（记录在 `comic_source/jm_api_domains_auto.json`，含 `previousDomains` 便于回滚/诊断）；否则自动路径只记 warning、不覆盖。
> - `selectDomain` 回退复用 `prepareApiDomainUpdate` 内部的探测结果，**不再追加第二轮探测**（不回退原文 §8-10 的"二次放大"约束）；自动选域关闭时首次使用只拉清单、不探测。
> - "首次使用"只认 settings[85] 为空或旧内置常量；升级前曾自动拉取过（无来源文件可查）的老用户不自动覆盖，交由 404 自愈/手动更新处理——与 §8-5 的覆盖定义一致。

### P1-1 版本号指纹（降为可选）
- 实测 2026-11-29：`tokenparam` 用 2.0.11 / 2.1.14 / 1.0.0 请求 `cdnutc.cc/setting` 全部 200 → 版本号不影响可用性。故此项**不列入 P0**，仅在需要与站点对齐时改 `jmAppVersion` 默认值（`jm_headers.dart:14`）；改动须保持 `validatedJmAppVersion` 规则不变。

### P1-2 `X-Requested-With` 取值（明确不改）
- 实测 `com.example.app` / `com.JMComic3.app` / 空值请求同一 API 全部 200 → 两组取值均可。**本计划不改**；若未来出现专门针对包名的风控证据再评估。

### P1-3 图床随域名刷新（按 06 M1 修正）
- 现有 `updateImgUrl(channel)`（`jm_network.dart:245-256`）从 `/setting?app_img_shunt=N` 取 `img_host`。**06 复核证实 `img_host` 是随分流档位/请求轮换的字段，不存在唯一「官方当前值」**（shunt1 两轮分别 `cdn-msp.jmapiproxy1.cc` / `cdn-msp2.jmapiproxy1.cc`；shunt2/3/4 分别 jmdanjonproxy 的 msp/msp2/msp3；`cdngwc.net` → `cdn-msp12.jmdanjonproxy.xyz`）。项目默认 `cdn-msp.jmapiproxy3.cc` 实测 200/77868B，可用。
- 因此本项改为：**不把单次返回值当目标值**；只在用户主动刷新/分流切换时更新，且必须尊重用户手选分流（`settings[37]`）。属可选，风险高可缓。

### P2-1 连接复用（02 S10，06 M3 补）
- JM API 每次新建 Dio/HttpClient（`jm_network.dart:114-119,371,460`），无 keep-alive；可为 JM API 维护一个长生命周期 Dio（只读不改语义），降低 TLS/连接重建失败率。低风险补充项。
### P2-2 5xx 响应体诊断（02 S11，06 M3 补）
- `receiveDataWhenStatusError: true` 已读取 5xx 体，且 `MyLogInterceptor.onError` 会把 `err.response?.data` 记入日志（`app_dio.dart:64-75`）；但业务层 catch 只用 `e.message`（`jm_network.dart:434-436`）。可把 5xx 体的 `errorMsg` 提取进错误文案（诊断/提示用）。
### P2-3 清理 S15/S17 死代码与重复判断
- `maybeSelectDomainOnStartup()` 无调用点（`jm_network.dart:298-304`）；`_get` 有两行重复 `if (!sourceEnabled)`（`:362-363`）。可维护性清理，低风险。
### P2-4 补 5xx 回归测试（S18）
- 现有 `test/jm_*.dart` 无 5xx 断言；随 P0-2 一起补，防止回归。
## 5. 不执行的内容

- 不改 API 路径、加密算法、header 集合本身（E3 已证实不过时）。
- 不改 `lib/network/app_dio.dart` 的全局 `RetryHttpClientAdapter`（其他源共用，改动回归面不可控）。
- 不为 18comic 网页端做 Cloudflare 挑战处理（app API 不在挑战后，E3）。
- 不改其他源（picacg/eh/nhentai/pixiv/komiic）的网络层。
- 不引入新依赖。
- 不做 release 构建、不卸载应用、不 `adb uninstall`。
- 不改 `settings` 槽位顺序/索引；不迁移用户数据。
- 不改动 `docs/调研/JM-500-502/` 下的调研文档正文（只允许在计划回写区记录引用）。

## 6. 具体执行步骤

1. 读齐：`jm_network.dart` 全文（重点 96-188、245-256、298-436）、`jm_headers.dart`、`lib/base.dart:130-150`、`lib/network/app_dio.dart:160-230`、`test/jm_relogin_profile_test.dart`（学习既有测试注入方式）。
2. 提取常量：新增 `kDefaultJmApiDomains`（位置：`jm_network.dart` 或 `jm_headers.dart`，二选一并注明），P0-1 两处引用。
3. P0-1：改 `lib/base.dart` 的 settings[85] 默认与 `_domains` fallback。
4. P0-3：改 `_tryFetchAndDecrypt`（BOM/空白清洗）；改 `selectDomain` 失败回退；`warmUpOnStartup` 首次使用分支。
5. P0-2：在 `_get` 内实现 5xx 重试 + 跨域切换 + 退避，保持 401/404 现有分支顺序不变；日志打点。
6. P1-1：改 `jmAppVersion` 默认值。
7. 测试（新增，全部用现有注入钩子，不真连网）：
   - `test/jm_domain_fallback_test.dart`：selectDomain 探测全失败 → 断言调用了 `domainListOverride`/`prepareApiDomainUpdate` 路径（可用 override 注入）；
   - `test/jm_5xx_retry_test.dart`：用 `dioFactoryOverride` 注入 fake Dio，模拟前 2 次 503、第 3 次 200 → 断言重试次数、每次域名变化、最终成功；模拟全 5xx → 断言有限次数后失败且文案含重试次数；
   - `test/jm_domain_bom_test.dart`：`_tryFetchAndDecrypt` 的 BOM 清洗行为（可把清洗提为纯函数 `stripJmDomainListPayload` 后直测）；
   - `test/jm_default_domains_test.dart`：默认清单常量与 `base.dart` 默认值一致且等于当前官方清单。
8. 跑：`flutter test test/jm_domain_fallback_test.dart test/jm_5xx_retry_test.dart test/jm_domain_bom_test.dart test/jm_default_domains_test.dart test/jm_relogin_profile_test.dart`；再跑一遍 `flutter test test` 中所有 `jm_*` 定向用例（避免回归）。
9. `flutter analyze`（口径：触碰文件 0 新增；不得出现新 error）。
10. 回写本计划回写区（事实层 + 经验层）；同步 `docs/架构/jm-images.md`（若新增模块页则按架构规范建 `jm-network.md` 并补总览入口）；把真机未验项登记到 `交接待办.md`。

## 7. 验收标准

> **目标边界（防止承诺代码做不到的事）**：本计划只承诺「5xx 时自动换域重试、首次使用自动拉清单、错误文案可操作」，**不承诺**「高峰 + 开节点时不再出现 5xx」——后者属出口节点/上游服务端层，代码无法根治。真机验收只验「自动恢复行为是否生效」，不验「5xx 是否消失」。

- [ ] 新增 4 个测试文件全部通过；`test/jm_relogin_profile_test.dart` 等既有 jm 用例不回归。
- [ ] `flutter analyze` 对触碰文件 0 新增 error/warning。
- [ ] `_get` 对 5xx 至少重试 4 次且每次换域；全 5xx 时最终错误文案含「已重试 4 次」与最后一次域名。
- [ ] `selectDomain` 在探测结果 null 时确实触发了拉清单（通过测试断言 override 被调用）。
- [ ] `stripJmDomainListPayload`（或等价函数）对带 BOM 的上游密文能解出清单；对非法输入返回空且不抛。
- [ ] `settings[85]` 默认值 / `jm_network.dart` fallback 均为 `www.cdnbtd.cc,www.cdnutc.cc,www.cdngwc.net,www.cdngwc.club`，且两处同一常量。
- [ ] 真机（用户）：首装/清数据后打开 JM 列表不再需要手动「自动更新」；5xx 场景有可见重试行为。**未验则状态为部分完成。**

## 8. 风险或注意事项

1. **5xx 重试可能放大服务端压力或触发风控**：必须限次（≤5）+ 退避 + 仅特定状态码；不并发放大。若上游持续 5xx，最终仍要失败并给出可理解文案。
2. **换域与登录态**：cookie jar 与域名无关（`CookieJarSql` 全局），换域不需要重登；但若换域后 401，应按现有 401 分支重登一次，不得递归。
3. **`prepareApiDomainUpdate` 内部也可能 5xx/超时**：必须吞异常并保留旧清单（现有 `Res.error` 行为），不得让启动阻塞。
4. **BOM 清洗的范围**：只清洗开头的 `\uFEFF` 与空白，不改变 base64 内容；清洗后仍失败要记录原文前 16 字节（脱敏）。
5. **默认值改动对老用户无效**：`settings[85]` 已有值不会自动覆盖；P0-3 的「首次使用」判定必须覆盖「settings[85] 为空或等于旧内置常量」两种情况。
6. **不碰全局 adapter**：已核实其 5xx 分支不可达；改它会影响其他源，属越界。
7. **测试不得真连网**：全部用 `dioFactoryOverride` / `domainListOverride` 注入；若某断言必须真网络，标「未确认」并改成手工验收项。
8. **环境层不可根治**：业务 5xx 的 92.3% 落在 23:00–02:59，且与出口节点 `cf-ray` 地区相关（AMS/SIN/NRT/LAX）；代码只能换域/重试/提示，不能消除上游抖动。验收与用户沟通都必须写清这一点。
9. **不能把单次 `/setting` 的 `img_host` 当稳定值（06 M1）**：该字段按 `app_img_shunt` 与请求轮换；项目默认 `cdn-msp.jmapiproxy3.cc` 实测 200/77868B。自动写 `settings[86]` 前必须尊重用户手选分流（`settings[37]`）。
10. **5xx 重试必须排除登录与探测路径（06 M3）**：`login()` / `reLoginFromStored()` 与 `_probeDomains` 若也重试，会放大为 N× 登录请求，反而更像异常流量/触发风控。
11. **快照型证据有时效（06 M4）**：`cdngwc.club/login` 复核时已从 500 恢复 401（`cdnbtd` 503 仍可复现）；`cdnsha/cdnntr` 停放页需移动 UA 复现。计划验收不得依赖某一时点的 5xx 单点。
8. **工作区基线漂移**：本会话期间仓库 HEAD 已从 `068b0c1` 变到 `72f9df9`（其他会话的测试改动）。执行前必须 `git status`，不得覆盖/回退别人改动。

## 9. 诊断思路与关键结论

用户：【首次使用 JM 老 404，得手动更新一次；5xx 重试多次勉强成功；换节点可解决；怀疑请求方式过时，让我去 GitHub 查】
实测：内置 4 域名全部失效（CF 403 / 域名停放），上游清单已换血；API 协议、加密、header 本身不过时（同套 token 请求新域全 200）；5xx 按域分化（cdnbtd.cc 全 503）→ 换节点有效说明与出口 IP/CF 判定相关。
代码：5xx 零重试零换域（F6/F7），拉清单仅 404 触发（F5），首次使用用死域名（F1），拉清单还可能因 BOM 失败（F9）。
决定性证据：E1（内置清单死）+ F1/F5（首次使用无兜底）+ F6（5xx 不恢复）→ 三条叠加即用户现象。
关键假设：
- 假设 A：上游 TOS 清单文件持续带 BOM。若某时段不带 BOM，清洗逻辑仍正确（幂等）。
- 假设 B：`cdnbtd.cc` 的 503 是区域/出口相关而非永久下线。若永久下线，问题退化为「选域要把死域排除」，P0-3 的失败计数/回退仍必要。
- 假设 C：JM 服务端对 `tokenparam` 里的版本号不严格校验。若严格，P1-1 升版反而增益；若拒绝，需回退。执行时如遇 401/4xx 变多，应先回退 P1-1 再排查。

## 10. 执行约束

执行 AI 必须遵守：

- 只执行本计划明确列出的范围；如遇到影响结果的不确定点、计划与项目冲突，或涉及破坏性/高风险操作，必须先向用户确认。
- 执行前先将顶部状态改为“执行中”，并更新“最后修改时间”。
- 执行前提炼本计划的核心目标与产品语义；涉及多模式、多角色、多数据源或多状态分支时，必须明确读取来源、操作目标、保存位置和失败处理。
- 执行时按用户可见的完整工作流验收，不能只改或只测单个接口、组件、按钮。
- 执行完成前按验收标准逐条自查；只完成部分能力时，不得标记为已完成。
- 不得删除、覆盖或重写本计划原文；执行结果只能按“执行者 + 时间”追加到文档末尾的“执行结果回写”区。
- 回写时必须同步更新顶部状态与“最后修改时间”：全部完成为“已完成”，仅部分完成或执行失败为“部分完成”，用户取消或明确不再执行为“已废弃”。
- 回写分事实层与经验层。事实层每次必填；经验层按触发条件填，本轮真涉及即必填，未涉及标“本轮无”，不得整体省略。
- 失败或部分完成后的修复应另开新计划，不修改本计划原文。

## 11. 项目硬约束（摘自 AGENTS.md / CLAUDE.md，必须遵守）

- 应用构建只允许 `debug` 和 `profile` 模式；禁止 `flutter build ... --release` 及等价命令。
- 禁止使用带 release 模式的安装辅助工具；安装前确认 APK 已生成并指定明确设备 ID。
- 未经用户明确批准，不得 `adb uninstall`、不得用未经确认路径的 `flutter install`、不得执行任何可能删除应用数据的命令。
- 切换工作树前先 `git worktree list`；目标已存在时 `EnterWorktree` 只传 `path`，新建只传 `name`，不得同时传。
- 文档规范：编号 = 主题；同主题后续追加章节，不开新编号；新主题取最大号 +1；顶部写 `涵盖:` 与 `状态:`。

## 12. 执行结果回写

### 执行者：exec-jm30（执行子代理） · 时间：2026-11-29 15:05

**事实层（每次必填）**

- 验收/测试流程：4 个新增测试文件逐个单跑全绿（`jm_default_domains_test` 4、`jm_domain_bom_test` 4、`jm_domain_fallback_test` 4、`jm_5xx_retry_test` 4）；`jm_relogin_profile_test.dart`（3）与 `comic_source_preferences_request_test.dart`（5）全绿，合计 `+24`。`flutter analyze --no-pub` 对 3 个 lib 文件 + 4 个测试文件 `No issues found`。批量跑 14 个 `jm_*` 文件得 `+155 -6`，逐条定位后 6 条均为**既有/环境问题**：3 条仅 `(tearDownAll)` 的 Windows `PathAccessException errno 32`（测试体全过）、`jm_page_loader_test` 1 条文件租约断言、`jm_download_image_encoding_settings_test` 1 条 fresh-install 持久化断言、`jm_recombine_memory_settings_save_test` 10 分钟挂起；把 P0-1 临时回退后 encoding/page_loader 仍同数失败 → 与本轮无关。`round19_feedback_six_sources_workflow_test.dart` 在收窄 `_post` 后 `+49 -1`，4 条 JM 相关红全部转绿；唯一残留 `six-source local batch ... SQL`（`no such table: main.B`，单跑同样失败，发生在本地收藏夹具、与本轮改动无调用关系，未改测试）。
- 实际完成了什么：
  - **P0-1**：`jm_headers.dart` 新增 `kDefaultJmApiDomains`（单一来源）与 `kLegacyJmApiDomains`（仅首次使用判定）；`base.dart` settings[85] 默认值与 `JmNetwork._domains` fallback 都引用同一常量，索引/顺序未动。
  - **P0-2**：`_get` 实现 5xx 换域重试（500/502/503/504/520/521/522/524，最多 4 次重试、退避 0.5/1/2/2s + ±20% 抖动、每次轮转下一个候选域名、失败文案含「已重试 4 次」与最后域名、warning 日志）。按 lead 决策**`_post` 不做 5xx 重试**（非幂等 toggle/评论重复风险 + JM 可能用 5xx 表达业务失败；既有 round19 夹具为证），保留原 401 重登/200 静默降级语义；登录/探测天然不进入重试链。
  - **P0-3**：新增纯函数 `stripJmDomainListPayload`（只剥离开头 BOM/空白、幂等），`_tryFetchAndDecrypt` 清洗后解密失败时记**脱敏前缀**（前 16 字节 hex + len，不落原文）；`selectDomain` 探测全失败 → 回退官方清单并复用 `prepareApiDomainUpdate` 内部探测（不重复探测）；`warmUpOnStartup` 首次使用分支**不依赖 settings[15]**；自动写 settings[85] 只覆盖「空/新内置/旧内置/本应用上次自动写入」的值，来源记录写 `comic_source/jm_api_domains_auto.json`（含 previousDomains），否则保留用户手填值；404 自愈改走保护版刷新。
- 本轮执行边界：本轮覆盖：§4 的 P0-1/P0-2/P0-3 与 §6 步骤 1–7、9、10 的 P0 部分；本轮明确未覆盖：P1-1/P1-2/P1-3/P2-1/P2-2/P2-3/P2-4（按用户"只做 P0"）、`_post` 5xx 自动恢复（明确后续项）、真机依赖项（首装/清数据、5xx 场景恢复）、`交接待办.md` 登记（按文件边界由 lead 处理）。
- 大概执行过程：读齐计划 + 06 审查 M1/M3/M4 + 代码与既有测试注入方式 → 先落 P0-1 常量与两处引用 → 落 P0-3 纯函数/回退/首次使用/用户手填保护 → 落 P0-2 GET 重试 → 4 个测试逐个跑通 → analyze → 回归时发现 round19 4 条 JM 红源于 `_post` 全量重试（临时把重试上限置 0 复跑 4 条全绿，确认归因）→ 上报 lead，按决策收窄 `_post` → 复跑 round19 转绿（残留 1 条无关夹具）→ 回写本计划。
- 是否遇到问题：① `_post` 全量 5xx 重试与既有 round19 六源 JM 用例的「500=业务失败」夹具冲突（4 例红），已上报并按 lead 决策收窄，复跑转绿；② 批量并发跑 14 个重 I/O `jm_*` 文件在 Windows 上产生 errno 32 假红，改为逐文件定位；③ `FormatException` 自带输入内容，日志改为只取首行 + 脱敏前缀。
- 是否有未完成事项：① 真机验收（首装/清数据后 JM 列表不再需手动"自动更新"；5xx 场景有可见换域重试）；② `_post` 5xx 自动恢复（后续项，需幂等/去重设计）；③ round19 残留 1 条 local batch SQL 夹具红、`jm_*` 6 条既有/环境红待 lead 判定是否另行处理；④ 升级前自动拉过清单的老用户（无来源文件）不在"首次使用"自动覆盖范围，依赖 404 自愈/手动更新（与 §8-5 定义一致）。
- 相关文件或结果位置：`lib/network/jm_network/jm_headers.dart`、`lib/network/jm_network/jm_network.dart`、`lib/base.dart`；`test/jm_default_domains_test.dart`、`test/jm_domain_bom_test.dart`、`test/jm_domain_fallback_test.dart`、`test/jm_5xx_retry_test.dart`。真机未验项由 lead 登记。

**经验层（触发即填，未触发标"本轮无"）**

- 架构决策与理由：默认域名常量放 `jm_headers.dart`（JM 协议/服务配置常量层，依赖面小，`base.dart` 可直接引用；若放 `jm_network.dart`，base 为取一个字符串要连带 dio/cookie/settings 持久化依赖）；5xx 重试放请求层而非全局 adapter（5xx 在 dio `validateStatus` 之后才成异常，adapter 看不到 = F7；且共享 adapter 会波及全部源）；`_post` 不重试（非幂等 toggle/评论重复 + 业务失败语义）；手填保护不新增 settings 槽（索引冻结），用"内置值/历史内置值/本应用自动写入值"三态 + 独立来源文件判定。
- 接口/行为契约：`_get` 5xx → 最多 4 次重试、每次 +1 轮转域名、最终错误 `statusCode`=最后状态且文案含「已重试 N 次」+最后域名；`_post` 5xx **不**重试；`selectDomain()` 探测全失败会尝试官方清单，但只覆盖未手填的 settings[85]；「首次使用」= settings[85] 空或旧内置常量，且不依赖 settings[15]；上游清单密文仅洗开头 BOM/空白（幂等）。
- 根因推理链：内置清单全失效（E1）+ 拉清单仅 404 触发/首次使用无兜底（F5）+ 5xx 零重试零换域（F6）+ 清单带 BOM 解码失败（F9）叠加 = 用户现象；本轮修前三条（BOM 作为放大器一并修）。
- 踩坑与"不要再走的路"：不要把 5xx 重试加进 `_post`（round19 用 500 表达业务失败是现成反证，且 toggle/评论非幂等）；`selectDomain` 回退不要再探测一轮（`prepareApiDomainUpdate` 已探测）；`FormatException` 的 toString 会带原文，日志必须截首行；Windows 上并发批量跑重 I/O 测试会产生 errno 32 假红，回归应逐文件或小并发。
- 技术约束/铁律：settings 索引冻结（base.dart 只改 85 默认值一行）；不改全局 adapter；不新增依赖；测试不真连网（全部 `dioFactoryOverride`/`domainListOverride` 注入 + `retryDelayOverride` 零等待）；不用 PowerShell 写 Dart 源码。
- 模块职责演变：`JmNetwork` 新增一项小职责——域名清单"来源记录"（`comic_source/jm_api_domains_auto.json`），仅服务自动写回滚/诊断，**不**与 ComicSource 数据文件耦合（避免被 `saveData()` 覆写）。
- 残余风险/未验证假设：真机 5xx 恢复未验；`_post` 仍可能一次失败（用户写操作需手动重试）；探测判据仍只认 401（若新清单全返回其它 4xx 会判失败）；`_get` 先 5xx 重试再遇 404 自愈时最多约 10 个请求（罕见、有界）；环境层 5xx 不可根治（§8-8 不变）。
- 跨轮诊断模式（可选）：定位"新语义导致既有测试红"时，A/B 单点（临时把 `_maxJmDomainRetries=0` 或回退单个常量）跑同一用例对比红数，比翻历史日志更快更准；回退后务必恢复并重跑。