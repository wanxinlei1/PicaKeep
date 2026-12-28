# JM 2083 × 3052 原尺寸重排内存修复记录

> 2026-11-03 合同更新：下文“多帧 GIF 拒绝”的历史结论已被 GIF 原字节保存替代；需要重组的非 GIF 多帧图仍拒绝。当前边界见 [JM 图片架构](../../架构/jm-images.md)，本次七文件专项 **111 通过 / 0 失败 / 0 跳过**，结果见 [GIF 兼容复验事件](gif-compatibility-20261103.jsonl) 与 [逐文件统计](gif-compatibility-20261103.summary.json)。本目录仍属本机验证产物，具体复验命令与结果也已回写 [JM 保存说明](../../jm-download-storage.md)。历史测量和测试数量保留原日期口径，不与本次相加。

2026-10-12，本次处理用户再次提供的 JM 下载拒绝：压缩输入 **585,520 bytes**，图片 **2083 × 3052**。旧准入估算为 **153,746,624 bytes**，超过 128 MiB。当前改为按阶段估计存活缓冲区、共享串行解码和有界编码；没有提高 64 MiB 输入上限或 128 MiB 工作上限，也没有缩小图片或把乱序原件当作完成页。

**本轮分析已完成：lib/test 无问题，当前 AI 四文件复验 40 项全部通过。** 已结束的全量诊断为 **4382 passed / 55 skipped / 12 failed**；新版复验按 suite/name 覆盖全部 12 项失败，不将两轮相加或称为一轮全绿。JM **64/0/0**、资源 **50/0/0**、归档路由 **22/0/0** 为对应历史专项，JM 生产源码保持不变。按用户要求没有新打包、安装、卸载或清除数据；四项现场检查未执行。最终证据见 [analysis-verification.json](analysis-verification.json)。

## 最终分析结论

| 范围 | 实际结果 |
|---|---|
| 全量诊断 | [4382 通过、55 跳过、12 失败](flutter-test-ai-fixture-candidate.summary.json)，runner 13:46，协议 829,567 ms；不是当前源码的一轮全绿。 |
| 当前 AI 四文件复验 | [40 通过、0 跳过、0 失败](ai-current-ui-targeted.summary.json)，外层 37.432 秒、协议 34,367 ms；逐 suite/name 覆盖上述全部 12 项失败。 |
| lib/test 分析 | [No issues found](flutter-analyze-acceptance.log)，分析输出 9.6 秒、外层 12.875 秒；diff check 退出码 0。 |
| 最后源码范围 | [884 项冻结清单](source-freeze.json)，874 个 Dart 文件及 10 项配置；23:11:03 冻结，23:11:54 核验，复验/分析后完全一致。 |
| 打包与现场 | 本轮没有新 APK；21:41 APK 仅历史。没有安装、卸载或清数据；[四项现场清单](manual-checklist.md) 全部未执行。 |

全量诊断时共享页面和测试发生变更，完整 [日志](flutter-test-ai-fixture-candidate.log)、[事件](flutter-test-ai-fixture-candidate.jsonl) 及 [55 项跳过清单](flutter-test-ai-fixture-candidate.skips.json) 保留。当前复验使用最新页面和测试，仍检查真实排队/立即引导合同；不是简单删去旧失败或改写全量结果。旧测试行号无法精确还原，不宣称已证明旧 12 项的单一根因。

本次执行与核验逻辑记录在 [verify-current-analysis.ps1](verify-current-analysis.ps1)：按事件的 suite/name 关联旧失败与新成功结果，冻结后复验、分析并比对源码。无需用本报告把 4382 与 40 相加；对应专项也互有重叠，保持各自范围。

## 根因、修复和证据

| 证据 | 判断 | 实现或验证路径 |
|---|---|---|
| 用户报告 E=585520、W=2083、H=3052；旧 `2E + 24WH = 153746624` | 原始压缩文件已取得，拒绝发生于完整像素重排的内存准入。不是图片品质开关、磁盘不足或下载时登录失败的证明。 | [此前日志诊断](../round19-058-065/jm-recombine-log-diagnosis.md)、[准入及重排器](../../../lib/foundation/image_loader/jm_image_recombine.dart) |
| 合成同尺寸、同压缩长度 PNG 经真实 Flutter descriptor/codec 完成；源文件和内存源件 SHA-256 不变 | 该尺寸/长度组合可以在原上限内恢复完整尺寸。合成图片不等于用户原作品，不声称已重试原站作品。 | [13 项内存工作流](../../../test/jm_recombine_memory_workflow_test.dart)、[组合 JSON 事件](targeted-candidate.jsonl) |
| 解码前预留整份 128 MiB；活跃任务最多 1；下一任务在前一任务清理完毕后才解码 | 在线阅读与下载调用共享重排执行槽，避免多个完整 raster 同时解码后堆在编码队列。该数字是调度 reservation。 | `JmRecombine` 的共享 `ImageWorkScheduler`、并发及取消检查点测试 |
| PNG 逐行供给同一 zlib 流，IDAT 分块；大 JPEG 8 行一条带并使用 restart interval | 编码阶段不再建立第二幅完整重排 raster；保留原顺序算法和所有余数行。 | [有界编码器](../../../lib/foundation/image_loader/jm_streaming_encoder.dart) |
| PNG/JPEG 输入 × PNG/JPEG 输出四项完整像素检查通过；小 JPEG 与旧编码字节一致 | PNG 输出保持解码后完整 RGBA；大 JPEG 与旧整幅 quality100/YUV444 参考图的全部解码像素一致。JPEG 仍有损，不宣称与原 RGBA 无损相等或大图码流相同。 | 内存工作流四组合及小图回归 |
| 首次 HTTP 组合与编码器组合出现 `Unknown JPEG marker d0/d3`；最终实际 `package:image` 解码和完整像素比较通过 | 首次失败定位到条带 JPEG 多余完整填充字节；现在按 Huffman 符号确定实际熵边界，只移除已证明多余的填充，保留合法熵字节。 | [HTTP 组合原日志](targeted-candidate.log)、[编码器原日志](encoder-candidate.log)、[最终专项](targeted-acceptance.log) |

## 内存预算口径

令 `E` 为压缩输入字节，`P = W × H` 为像素数。这里 `P = 6,357,316`，`128 MiB = 134,217,728 bytes`。

| 口径 | 当前算式或结果 | 含义 |
|---|---|---|
| 旧工作估计 | `2E + 24P = 153,746,624 bytes` | 旧准入拒绝的复算值。 |
| 新解码阶段 | `2E + 16P + 1 MiB = 103,936,672 bytes` | 包含压缩输入复制、原生 raster、保守 decoder 工作区、straight RGBA 读回及 transferable 副本；原生句柄在编码前释放。 |
| 新 PNG 阶段峰值准入 | **110,634,605 bytes**，约 105.51 MiB | 在解码与编码阶段估计中取最大值；计入输入、转移 RGBA、可能尚未 GC 的读回、输出容量及紧凑副本、zlib/行缓冲。 |
| 新 JPEG 阶段峰值准入 | **126,810,406 bytes**，约 120.94 MiB | 大图条带编码；计入输出容量与紧凑副本、编码器表及条带增长缓冲。 |
| 执行槽 reservation | **134,217,728 bytes**，最多 1 个活动任务 | 在创建 `ImmutableBuffer` 前预留整个工作上限。准入估计小于此值并不允许另一幅大图并行解码。 |

以上是源码计算和调度合同中的**逻辑有界估计**，不是采样得到的进程 RSS、PSS 或 GPU 内存峰值，也不是设备不会 OOM 的承诺。Flutter 原生 decoder、Dart GC、测试自身创建的参考图及应用其他组件都可能影响进程内存；需要在真实设备另采样，不能将 reservation、逻辑估计与 RSS 相加或互相替代。

算术使用 `BigInt` 比较未可信的宽高，再收窄为可诊断的整数。实际压缩字节上限仍为 64 MiB；超预算尺寸在完整 raster 解码前拒绝，多帧动画仍明确拒绝。JPEG 的格式尺寸和输出容量也有独立边界。

## 管线变化

1. 同一全局 JM 执行槽串行处理在线 reader 和下载的重排任务，在完整解码前预留 128 MiB。等待队列有界，最多 32 个待执行任务。
2. Flutter descriptor 读取尺寸后检查对应保存方式的阶段预算，再解码首帧并拒绝多帧动画。读回 `rawStraightRgba`，避免透明像素因预乘再保存而变暗。
3. 用 `TransferableTypedData` 将 RGBA 交给编码 worker；完整 raster、codec、descriptor 和输入 buffer 的原生句柄在进入编码阶段前释放。`Isolate.run` 返回输出，避免另一次完整 `SendPort` 输出复制。
4. PNG 按原算法映射行，使用一个 zlib 流和 64 KiB IDAT 块。大 JPEG 保留 quality100/YUV444，按 8 行条带编码并设置 restart interval；大图码流允许与原整幅编码不同。最多 65,536 像素且 MCU 数不超过 2,048 的小图继续旧整幅 JPEG 编码，保持已有小图字节合同。
5. 所有行都按原分段倒序规则恢复，除法余数全部归入最后源块。这里 10 段余 2 行、16 段余 12 行均有完整像素检查，输出尺寸保持 2083 × 3052。
6. `StreamImageAbortSignal` 可取消等待或运行任务。对外取消 future 可以立即收口，但原生/worker 或测试 phase gate 尚未收口时保留 reservation，防止下一幅提前解码；取消或失败不返回半成品，原件保持不变。
7. 已完成 reader 页的 abort signal 可能随 provider 保活，其尚未触发的 future 不应继续保留 completed ticket→原始压缩字节/编码输出的引用链。现在回调只持有独立 `_JmAbortBinding`，在重排 future 的 `finally` 清空内部 cancel 引用；已完成页保留 signal 时也能解除这条引用链。该修正属于引用生命周期合同，未把它写成已测进程 RSS 降低。

本地已下载缺页修复的真实重排分支也传入原下载的 abort signal，网络结束后的排队/原生恢复阶段沿同一个取消合同收口；对应生产路径在 [下载及本地缺页管理器](../../../lib/foundation/online_download_manager.dart)。

## 已通过的 13 项内存工作流

13 项在首次及最终组合中均通过。通过数量按 [最终 JSON 事件](targeted-acceptance.jsonl) 的 `suite.path`、`testStart.test.id` 和 `testDone.testID` 关联统计；排除 loading、setUpAll、tearDownAll 等 hidden 事件，避免并行文本进度把另一文件的计数归到本文件。

| 项数 | 真实生产路径和断言 |
|---|---|
| 4 | 2083 × 3052 PNG/JPEG 输入，分别输出 PNG/JPEG。PNG 用合法 tEXt 附加块及 CRC 还原精确 585,520 bytes；JPEG 为真实编码图片。PNG 比较完整 RGBA，JPEG 与独立旧整幅 quality100/YUV444 参考的完整解码像素一致；格式、尺寸、余数行及源文件/源字节 SHA-256 均检查。 |
| 1 | 合法 CRC 的 5000 × 5000 PNG 元数据超预算，在完整 raster 前拒绝；源字节 SHA-256 不变。 |
| 1 | 真实两帧 GIF 以 `jm-recombine-animation` 拒绝；帧源字节不变。 |
| 1 | 小尺寸 JPEG 与独立旧整幅 quality100/YUV444 编码的输出字节完全一致。 |
| 1 | 两幅真实大图调用经 phase gate 顺序解码；最大活动数为 1、reservation 不超过 128 MiB，两幅均完成。 |
| 1 | 排队任务取消后及时返回 `ImageWorkCancelled`，不启动该任务的 decoder；前一任务及后续新任务可正常完成。 |
| 2 | 解码/编码检查点取消，对外取消收口时 reservation 仍保留；释放检查点并完成清理后，下一任务才解码，取消任务不发布完成结果，源件哈希不变。 |
| 2 | 解码/编码检查点失败，原错误保留、lease 清零；下一幅真实图片可以完成，源件不变。 |

测试使用中性本地图片与真实生产 decoder、重排和 encoder；phase hook 只控制检查点等待/失败，不替换生产转换。没有获取用户图片、访问原站或使用账号。

## JPEG 兼容及 HTTP 持久化修正

`package:image` 的独立条带 JPEG 编码在熵内容恰好按字节对齐时，可以额外附加一个完整 `FF00` 全一填充字节。单幅 JPEG 的 decoder 容忍方式不能直接沿用到 restart 边界：部分消费者随后会将 marker 留在错误的位置，触发 `Unknown JPEG marker d0/d3`。实际熵内容最后一个字节也可能合法地是 `FF00`，因此不能单纯匹配后缀后删除。

当前编码器读取首条带的 Huffman 表，按本条带真实 MCU 数消费 DC/AC 符号及其位数，校验剩余填充位，再确定 scan 边界。只去掉已经证明多余的完整 `FF00`，保留合法末尾熵字节；这一过程不建立系数图或另一幅完整像素图。新增正反夹具分别验证“多余填充确实删除”和“合法熵字节完整保留”。257 × 273 奇数边界/尾条带、3 × 16385 细长图以及两个填充夹具均经实际 `package:image` 解码，对照旧 quality100/YUV444 JPEG 完整像素通过。

HTTP PNG 用例此前在任务完成回调后立即读持久队列，早于异步保存完成。现在等待真实 `persistQueue` 收口，再保留“队列为空”的业务断言。两种保存方式的真实 HTTP 下载和补章均通过：只请求缺页，原完成文件 SHA、前章 DB 状态及完成集合保持；编码、扩展名和 2083 × 3052 尺寸核对成功。没有通过放宽成功条件或改写旧页消除失败。

## 最终专项验收

主任务统一运行七文件组合，[日志](targeted-acceptance.log) 末尾为 `00:48 +64: All tests passed!`。按 [JSON 事件](targeted-acceptance.jsonl) 逐文件统计如下，全部成功且无跳过：

| 文件 | 通过 | 覆盖 |
|---|---:|---|
| [jm_recombine_memory_workflow_test.dart](../../../test/jm_recombine_memory_workflow_test.dart) | 13 | 报告尺寸/长度、完整像素、原件哈希、串行预算、取消及失败检查点。 |
| [jm_streaming_encoder_test.dart](../../../test/jm_streaming_encoder_test.dart) | 12 | PNG 像素/CRC/有界输出；大小 JPEG 旧参照、奇数/细长条带及合法/多余 FF00 区分。 |
| [jm_download_http_test.dart](../../../test/jm_download_http_test.dart) | 11 | 真实 HTTP、两保存方式、缺页续传、原文件及 DB/队列状态、截断 gzip 和普通 Pica 相邻回归。 |
| [jm_recombine_limits_test.dart](../../../test/jm_recombine_limits_test.dart) | 12 | 分阶段准入、边界算术、动画与错误诊断、保存编码合同。 |
| [jm_page_loader_test.dart](../../../test/jm_page_loader_test.dart) | 12 | reader 下载/恢复任务、缓存及取消/失败行为。 |
| [jm_reader_production_modes_test.dart](../../../test/jm_reader_production_modes_test.dart) | 1 | 真实 sharpFirst/previewFirst，两书首/中/末、冷/暖像素、请求及源件/缓存 SHA。一个注册测试内含这些生产组合。 |
| [jm_download_image_encoding_settings_test.dart](../../../test/jm_download_image_encoding_settings_test.dart) | 3 | 保存方式设置及任务默认合同。 |
| 合计 | **64** | **0 skipped / 0 failed，48 秒**；包含相邻合同，不将全部 64 项都称为新增修复测试。 |

该七文件 runner 用时 48 秒；[组合摘要](targeted-acceptance-summary.json) 的外层墙钟为 50.879 秒，两者分别记录。真实作品、真实设备内存/性能及后台行为的四项操作见 [现场清单](manual-checklist.md)。

## 资源收尾及全量快照

后续检查修正两处资源边界：上文的 `_JmAbortBinding` 避免成功 reader 页的 pending abort future 保留重排数据，本地缺页修复在生产分支继续传递 abort。四文件资源复验 [final-resource-targeted.log](final-resource-targeted.log) 末尾为 `00:40 +50: All tests passed!`，按 [JSON 事件](final-resource-targeted.jsonl) 关联统计：JM 内存工作流 13、JM page loader 12、真实 HTTP 下载 11、AI 封面 loader 14，合计 **50 passed / 0 skipped / 0 failed**。这些与上面 64 项存在重叠，不相加成 114 项独立测试。

首次全量候选末尾为 **4389 passed / 55 skipped / 1 failed**；失败是 `ai_cover_loader_test.dart` 的 `tearDownAll` 删除临时目录时 `PathNotFoundException / errno = 2`。完整 [日志](flutter-test-cleanup-candidate.log)、[事件](flutter-test-cleanup-candidate.jsonl) 和 [摘要](flutter-test-cleanup-candidate-summary.json) 原样保留，摘要 `success: false`；此轮不算全量通过。

封面测试退出时，当前 scheduler 完成并不代表被取消的 cache writer、临时池、五秒发布租约和后续 quota 操作全部完成。现有 fixture 在删除目录前有界等待 `ImageTemporaryPool`、quota pending reservations/IO 均归零，执行 `quota.drain()`，严格断言归零及无 `.part`；然后才恢复 quota 并删除目录。清理错误继续暴露，没有捕获吞掉异常或取消相关断言。以上真实清理收尾由资源四文件复验覆盖。

清理修正后、末次测试文件变更前的全量已完成，保留的 [日志](flutter-test-pre-test-change.log) 末尾为 `04:37 +4389 ~55: All tests passed!`。[JSON 摘要](flutter-test-pre-test-change-summary.json) 核得 **4389 passed / 55 skipped / 0 failed**、`success: true`、`errors: []`；摘要外层墙钟为 **280.983 秒**，与 runner 的 04:37 分别记录。完整原始事件见 [flutter-test-pre-test-change.jsonl](flutter-test-pre-test-change.jsonl)。该成功结果属于变更前快照。

此轮成功结果绑定 [旧 source manifest](source-freeze-prior-test-change.json) 中 **873 个 lib/test Dart 文件**及各自 SHA-256。随后 `test/ai_conversation_steering_workflow_test.dart` 于 **2026-10-12 21:43:13 +08:00**、`lib/foundation/ai/ai_conversation.dart` 于 **21:44:46 +08:00** 发生共享工作区变更。JM 生产及资源测试未变；不能据此声称全部 lib 未变，也不能把旧 APK 称为当前源码产物。

主任务于 **21:45:18 +08:00** 生成包含上述两处变更及 873 文件的 [阶段 source manifest](source-freeze-before-user-freeze.json)。该阶段重跑的 [历史日志](flutter-test-before-user-freeze.log) 末尾为 `05:10 +4390 ~55: All tests passed!`；[历史摘要](flutter-test-before-user-freeze-summary.json) 为 **4390 passed / 55 skipped / 0 failed**、`success: true`、`errors: []`，外层墙钟 **315.261 秒**。完整事件见 [历史 JSONL](flutter-test-before-user-freeze.jsonl)。共享 AI 测试随后又有更新，用户明确停止并行修改后再统一验收，不将该 4390 项历史直接套到最后源码。

停止并行修改前的 [分析日志](flutter-analyze-before-user-freeze.log) 在 **18.6 秒**报告 **5 条 info**：AI controller 一处 `if` 缺大括号，聊天页四处字符串拼接应使用插值。主任务以等价语法修正并格式化，保留其余共享 AI 实现，没有回滚并行功能。随后 [阶段清单](source-freeze-before-archive-fixture.json) 为 **874 条**，包括新增的 `test/ai_chat_initial_anchor_workflow_test.dart`；后续完整构建配置清单及最新测试范围另见下节，旧阶段不称当前最终验收。

该阶段的 55 项跳过不计为通过，逐项名称/文件及 runner 原因见 [历史清单](flutter-test-before-user-freeze-skips.json)；更早清单亦保留。最终诊断的 [55 项清单](flutter-test-ai-fixture-candidate.skips.json) 类别与 [此前条件说明](../round19-058-065/skipped-tests.md) 相同：原生图片引擎/显式夹具 27、022 外部原件/平台矩阵 13、特殊目录名/文件系统 13、显式原始任务挂载 1、可选 Explore 截图输出 1。具备夹具/宿主时仍可自动运行，不能全部归为手机手测。

## 相邻夹具收尾、运行中断和磁盘事件

锚点及 Svc 的 [最终定向日志](anchor-service-targeted.log) 为 `00:10 +4: All tests passed!`，[JSON 事件](anchor-service-targeted.jsonl) 核得 **4 passed / 0 skipped / 0 failed**：

- [真实 NaviPane 锚点](../../../test/ai_chat_initial_anchor_workflow_test.dart) 三项，历史分别为 20/200/2000 条，初次进入停在最新内容并避免挂载整个前缀。
- [真实 ServiceInfoPage](../../../test/service_info_local_runtime_test.dart) 一项，本地实际 HTTP 启动、重启、停止及 stopped receipts/native worker 收尾完成。该相邻验收不使用用户原站或账号，也不把它的 4 项归为 JM 重排测试。

首次 [JSON 读取竞态候选](anchor-service-targeted-candidate.log) 为 **3 passed / 1 failed**，Svc 在持久化尚未完整发布时读取 JSON 失败；后续 [平台恢复候选](anchor-service-targeted-platform-candidate.log) 同为 **3 passed / 1 failed**，测试结束时 foundation debug 平台变量尚未恢复。两轮原 [JSON 竞态事件](anchor-service-targeted-candidate.jsonl) / [平台事件](anchor-service-targeted-platform-candidate.jsonl) 保留。最终上述 4 项通过才是该夹具修复的成功结果，没有删除业务断言或把候选失败写成通过。

另一次全量运行在 **4390 passed / 55 skipped / 3 failed** 时因夹具及原生 worker 清理挂起而中断。[摘要](flutter-test-anchor-service-candidate-summary.json) 明确 `success: false`、`interrupted: true`、`protocolDone: false`：两项锚点夹具重复赋值 `App.dataPath`，一项 ServiceInfoPage 失败。完整 [日志](flutter-test-anchor-service-candidate.log) / [事件](flutter-test-anchor-service-candidate.jsonl) 保留；runner 没有发出 `done`，这轮不能算完整全量通过。只停止了已核实归属本次 Flutter runner 的 SDK 进程树，归属证据见 [进程记录](hung-fixture-owned-processes.json)。

D 盘一度可用空间为 0，造成冻结清单写入失败，以及 [0 秒报告写入失败](flutter-test-disk-full-candidate.log) / [对应事件](flutter-test-disk-full-candidate.jsonl) 中的 `writeFrom` 磁盘不足 `errno = 112`。这不是产品测试通过或产品业务失败的证明。主任务仅把自生成的 **6,627,660 bytes** CRLF/选项噪声日志移到 [E 盘归档](E:/picakeep-jm-verification-20261012-01a12dd5/git-diff-check-crlf-option-candidate.log)，未删除用户数据；随后记录 D 盘可用空间恢复至 7 GB 以上。该阶段清单完整重写为 874 条再继续运行；当前按用户最新要求只收口运行中的测试和分析，不新打包，未写预计值。

## 归档路由夹具及测试/分析收尾

再后一轮 [全量候选日志](flutter-test-archive-timeout-candidate.log) / [事件](flutter-test-archive-timeout-candidate.jsonl) 结束为 **4393 passed / 55 skipped / 2 failed，runner 04:45**：`reader_production_whole_routes_test.dart` 的真实归档 adapter 用例在固定 300 ms 等待后尚未 ready，`tearDownAll` 又未完成租约清理。该轮不算全量通过。

修正后的首次 [定向候选日志](archive-route-teardown-candidate.log) / [事件](archive-route-teardown-candidate.jsonl) 在 FakeAsync 跨区等待旧 future 时挂住，只记录到第一项注册用例启动，没有完成协议。保留的 [进程/命令元数据](archive-fixture-hung-processes.json) 记录对应 SDK runner；不能将注册的 22 项或 hidden setup success 写成 22 项通过。

最终 [归档/整图路由定向日志](archive-route-targeted.log)、[事件](archive-route-targeted.jsonl) 和 [摘要](archive-route-targeted.summary.json) 为 **22 passed / 0 skipped / 0 failed**、`success: true`、`failures: []`，协议用时 **15,827 ms**；文本 runner 为 00:12。该组合包括 JM/本地图集两显示模式 × 三布局、真实归档 adapter 预览/整图及成员/容器字节保持，以及预取和源身份作用域合同；不将全部 22 项归为归档或 JM 新修复。

为最终连续流程，D 盘系统管理的动态 pagefile 当时约 **43.3 GB**，保留其设置及文件。只将项目生成的 `build/app` 约 **2.93 GB**、`.dart_tool/flutter_build` 约 **1.19 GB** 完整迁到 E 盘，原项目路径改为 Junction：

| 原项目路径 | E 盘 Junction 目标 |
|---|---|
| `build/app` | `E:\picakeep-jm-verification-20261012-01a12dd5\android-app-build` |
| `.dart_tool/flutter_build` | `E:\picakeep-jm-verification-20261012-01a12dd5\flutter-build-cache` |

迁移保留目录内容，旧 debug APK 仍为历史 SHA-256 `7b06a98d3fcd12f6fa8a88d42e6fc1f34944de9e9b04a22d2a4ebcae39cacbfa`；`build/test_cache` 原有 Junction 保留。runner 临时目录改用 `E:\picakeep-jm-verification-20261012-01a12dd5\temp`，未修改 pagefile 或删除用户数据。

磁盘满遗留 tester **84924 / 62756** 按 [归属记录](disk-full-orphan-processes.json) 清理；另一个未知 runner 在检查时已自行结束，没有终止它。唯一 runner 的全量使用 **`--concurrency 2`**，用户随后明确“打包就不必了，分析就行了”：取消新构建及安装，收口已有全量诊断后，只复验最新 AI 四文件并分析，没有重复第二个全量。运行前 [旧阶段清单](source-freeze-before-ai-test-update.json) 为 878 项；最终 [清单](source-freeze.json) 扩展配置范围为 **884 项**，复验及分析后全部匹配。对应结果已在 [analysis-verification.json](analysis-verification.json) 收口。

该运行期间 `test/ai_chat_generation_workflow_test.dart` 于 **22:54:46 +08:00** 被共享工具修订，与 **22:53** 冻结哈希不同；随后 **23:06–23:08** 共享 `ai_chat_page.dart` 也变更。主任务保留这些变更，页面只读比对将其限定于 `_buildSendButton` 的空/有输入及空闲/生成中四态，页面其余部分的重构哈希一致；JM 生产文件始终未变。全量的 **12 项 AI 生成 UI 失败**保留原记录，最新四文件 **40 项通过**并按 suite/name 覆盖这 12 项。新测试保留队列和引导合同；旧行号无法精确还原，不把“过时断言”写成已证实根因。

## 变更前分析和 debug 产物历史

[变更前 lib/test 分析日志](flutter-analyze-pre-source-change.log) 为 `No issues found! (ran in 8.2s)`。[变更前 debug 构建日志](flutter-build-apk-debug-pre-source-change.log) 为 `assembleDebug` 59.1 秒，并确认生成 APK。随后 AI 生产文件变更，这些只属旧快照历史。当前分析已重新完成并无问题；按最新用户要求没有重新打包或安装，未执行 release 构建。

变更前 [产物校验记录](apk-verification-pre-source-change.json) 保留以下历史值。本轮不产出新 APK，该 **21:41** 产物不是当前源码的最新最终包：

| 字段 | 值 |
|---|---|
| 路径 | `D:\Flutter_Projucts\PicaComic\PicaKeep\build\app\outputs\flutter-apk\app-debug.apk` |
| 大小 | **228,435,535 bytes** |
| SHA-256 | `7b06a98d3fcd12f6fa8a88d42e6fc1f34944de9e9b04a22d2a4ebcae39cacbfa` |
| 文件写入时间 | `2026-10-12T21:41:05.1024468+08:00` |

曾独立核对该历史 APK 的大小和 SHA-256，与记录一致；AI 生产文件变更后，它不再是当前源码产物。未安装、未卸载、未清除设备数据；四项真实作品/设备验收仍全部未执行，见 [现场清单](manual-checklist.md)。

## 保留的候选失败

首次 [组合日志](targeted-candidate.log) 是 **49 passed / 2 failed**，42 秒。其中本文件 13 项均通过，当时整组未通过：

- PNG 实际 HTTP 下载/补章用例结束时，持久化队列仍有 completedChapters 已完成的任务，`expect(savedQueue, isEmpty)` 失败。已通过等待真实异步持久化收口修正，保留原队列断言。
- JPEG 实际 HTTP 下载/补章用例在 `package:image` 解码时遇到 `Unknown JPEG marker d3`。该消费者兼容问题已按真实熵边界修复并复验，保留首次失败记录。

首次 [编码器日志](encoder-candidate.log) 是 **8 passed / 2 failed**：大 JPEG 条带及细长图片条带用例由 `package:image` 报 `Unknown JPEG marker d0/d3`。这两项保留用于后续兼容修复对照，未将失败改写为通过。

最终专项已验证 JPEG 消费者兼容及 HTTP 缺页重试/检查点，首次失败日志保持原样。真实作品下载重试、设备内存及性能仍需现场验证。更大图片或不同压缩内容如果仍超阶段/输出上限，会继续明确拒绝。

## 原始证据校验

| 文件 | SHA-256 |
|---|---|
| [analysis-verification.json](analysis-verification.json) | `81D3D628CDD7456A56B4B1D5E2CB58A113CAEECCF17B1E80316C7903442A9B03` |
| [ai-current-ui-targeted.log](ai-current-ui-targeted.log) | `47C04EE090A89CC3CDB3DF798CC5A64F63CEF095B24155CDEB106CD3EE1E79AF` |
| [ai-current-ui-targeted.jsonl](ai-current-ui-targeted.jsonl) | `8B94A8ED6D72595211141237E5E31538F5AE999F665AD9072B86FFF2098280D3` |
| [ai-current-ui-targeted.summary.json](ai-current-ui-targeted.summary.json) | `2F951BC596EFBA35461EF2B9D419A80D7478690BF8D028B9581F9B0DD0508CD3` |
| [flutter-analyze-acceptance.log](flutter-analyze-acceptance.log) | `8FFB19BBB8B3A3FA2BC5FFDACFA2C39154D5D759DFD968589924341E5DC63094` |
| [verify-current-analysis.ps1](verify-current-analysis.ps1) | `778F8E0D55E021226D55FC217D1DE9F9E302A3E3CD0B4FB194129734310B38DE` |
| [archive-route-targeted.log](archive-route-targeted.log) | `A488921F573D0A00A092F99535237659967DDF4FFB4F98FE6ECA8AAC56E8297B` |
| [archive-route-targeted.jsonl](archive-route-targeted.jsonl) | `6340D7E108D7AD1C7470E867EBDEEB982700ED66492E6CC2C1DF09A39286B42B` |
| [archive-route-targeted.summary.json](archive-route-targeted.summary.json) | `3503C7521A7DB04B42AC0CC1FE98207D5FD5D412611F33D41679F6479D574F51` |
| [anchor-service-targeted.log](anchor-service-targeted.log) | `9B54CCADB614012886CB628DB712B96D67EB3A582A693EBA1506CE8F7B1A0C50` |
| [anchor-service-targeted.jsonl](anchor-service-targeted.jsonl) | `CBB199D5348EB7A6FC88707E756BB7DD20A7224ED67CCAC916D12A7053456C11` |
| [flutter-test-anchor-service-candidate-summary.json](flutter-test-anchor-service-candidate-summary.json) | `9D80AB820F6CAD4EC1D9F22042BC1014E5016EE32E4C5ED0247372D2FBF36178` |
| [flutter-test-before-user-freeze.log](flutter-test-before-user-freeze.log) | `D87BEE09FF62D4F568B848FB6AB80559898EFDB7CCA337A9B8E7300E0C82028F` |
| [flutter-test-before-user-freeze.jsonl](flutter-test-before-user-freeze.jsonl) | `B1D42B65EE356E53B535620DB05F3AE2D76FEAD5F852EDE7CD5F5316EE185F4C` |
| [flutter-test-before-user-freeze-summary.json](flutter-test-before-user-freeze-summary.json) | `1254453DDBA1AC77C4EDAFEE896050DBBB59FE3B279B27065C18539507819B77` |
| [flutter-test-before-user-freeze-skips.json](flutter-test-before-user-freeze-skips.json) | `B18345163450C79A1FECAC508E26FC359CF7CFC22F2F7087F2AAB26B8B1809A5` |
| [flutter-analyze-before-user-freeze.log](flutter-analyze-before-user-freeze.log) | `DAD3728406A460EA2325C915FAADE2D95B51A04DE14A0F098771AE14E21EF5DD` |
| [flutter-analyze-pre-source-change.log](flutter-analyze-pre-source-change.log) | `304A7D07FEFFB394AF06F252CEB0174F044D81D6C0B16A2C8F0658CA1779E433` |
| [flutter-build-apk-debug-pre-source-change.log](flutter-build-apk-debug-pre-source-change.log) | `545A5277F36EABA487661DCB88AABA71592316BBAA55DA6A87A9B52838BB4D16` |
| [apk-verification-pre-source-change.json](apk-verification-pre-source-change.json) | `6D444C76BA6471028486CD97AC189C3D79D9BA63C9685EA3031134FC6AE7B96D` |
| [flutter-test-pre-test-change.log](flutter-test-pre-test-change.log) | `F707C0CF1B9DE4DB389909159FC024E39A2D05DEC04D6D75231DE3728295BC01` |
| [flutter-test-pre-test-change.jsonl](flutter-test-pre-test-change.jsonl) | `457907A8F4EDE4DE724A2E7ADEAB4EF78CF86DD77C12CB1836C567053CB08E5F` |
| [flutter-test-pre-test-change-summary.json](flutter-test-pre-test-change-summary.json) | `C01893BECE37DCCFCF8614ACCFD650899556A59470BCE4EE8C4B98DFCDEC394A` |
| [flutter-test-pre-test-change-skips.json](flutter-test-pre-test-change-skips.json) | `B18345163450C79A1FECAC508E26FC359CF7CFC22F2F7087F2AAB26B8B1809A5` |
| [source-freeze-prior-test-change.json](source-freeze-prior-test-change.json) | `B29B2D0A1813C45D4276D2DD8831297C010E1597585BE506E74D97BA81282527` |
| [source-freeze-before-user-freeze.json](source-freeze-before-user-freeze.json) | `89BF7576E2CCB8E6F57F357D79EAEEA43B8D6BC59D2162DAE8B0481626ACEEF5` |
| [source-freeze-before-archive-fixture.json](source-freeze-before-archive-fixture.json) | `75ABD2026A6C3523D08BCC275E1A52C725A6E50D74097DBBFD5942E188BBCF37` |
| [source-freeze-before-ai-test-update.json](source-freeze-before-ai-test-update.json) | `780E07F95242BBC79800B0F7E5E1EECB19FF77766D72DCADEF8DA1B1A3A513E7` |
| [source-freeze.json](source-freeze.json) | `C89E6685205B066CC2D75678E28B3528DB314687E6AB6960F1370A13F51A47C8` |
| [final-resource-targeted.log](final-resource-targeted.log) | `8F1EFBD4065DCE052995D258F4E5365BBC7C62A14A08D78E81308E4CF4F6937C` |
| [final-resource-targeted.jsonl](final-resource-targeted.jsonl) | `59DFD16635CDE463DE2C34806BEDB99543E01BC743D7AE136CD819B97BE8E1EF` |
| [flutter-test-cleanup-candidate.log](flutter-test-cleanup-candidate.log) | `C1CA9522C7EEEAF28F93A0C2633BB2A274EACF76E785E1E08B60CBF6F6552841` |
| [flutter-test-cleanup-candidate.jsonl](flutter-test-cleanup-candidate.jsonl) | `96E025DEC36833BD2A45A5DE84E7F2B076A57086A096CF24BD45184F35D99F67` |
| [flutter-test-cleanup-candidate-summary.json](flutter-test-cleanup-candidate-summary.json) | `C6AF0722E8456B27BB853D91AF803BE326FC18998C4347DF8E434A34C1464300` |
| [targeted-acceptance.log](targeted-acceptance.log) | `E6881E425D1971FC534EFFF9E6317679281AA2BA4F595AA73A6293E10FCEBCE9` |
| [targeted-acceptance.jsonl](targeted-acceptance.jsonl) | `4707905B60B21263DBBB5A83AB96FE51DAC19F6159F4C9BA34DE0A88E0270BC5` |
| [targeted-candidate.log](targeted-candidate.log) | `427A172422F80ABD409D1B447833CAEDD768D6020C51B318ADD1B74B65BA8451` |
| [targeted-candidate.jsonl](targeted-candidate.jsonl) | `62098E8043646DC083BD91A8DCC373C30D49775897F7856A46758D073878047A` |
| [encoder-candidate.log](encoder-candidate.log) | `BCDF6A735364CDB5D40C7DFF5A5DEDC400AEA2AA483F367F314595FD915E3170` |
| [encoder-candidate.jsonl](encoder-candidate.jsonl) | `A55C54184403FFCA9BC3A0F9EF8BD5830B770883ABFFCF8810F1953FD7EF6F56` |

较早的第十九轮全量与 APK 记录见 [执行报告](../../round19-058-065-execution.md)，其中历史记录保持各自时间与代码范围；本次修复以这里的快照、专项及产物校验为准。

## 2026-10-18 053 追加：准入重算与文件输出

- 复算证据：旧口径 `E=1,939,432 / 3000×3600` 的 `admit` 为 PNG 189,095,921、JPEG 209,046,094；新口径 PNG 内存 134,117,464、文件输出（两种 encoding）124,881,872，均在 134,217,728 内。JPEG 内存因编码硬上限（49,648,576）拒绝，估计 140,678,800；生产阅读固定 PNG，下载固定文件输出。
- PNG 容量改为 zlib `deflateBound`（3000×3600 为 43,224,774 bytes）。stored-block 估算实测会被突破（噪声实际 43,224,749，超过 43,214,885），不可再作为硬上界。
- JPEG 最坏内容实测 44,342,356 bytes（4.11 B/px，opaque 噪声），`k` 由 3 上调至 4.5，留 10.7% 余量；3000×3600 平滑内容实际 E=844,645。
- 未打包、未安装、未真机；RSS 与 `JmRecombineMemory` 现场采样仍需真机验证。历史结论与表格不改。
- 2026-10-18 053 追加：`maxExecutionPending` 32→8；队列饱和用例验证第 9 个排队调用得到 `ImageWorkQueueExceeded` 且未启动解码。JM 页面并发被 clamp 到 `min(settings[79], 7)`：它与 reader 共享 8 槽重组队列，留至少 1 槽，避免 16 页突发时第 9 页拿到 `ImageWorkQueueExceeded`；非 JM 源仍按 `settings[79]`（≤16）。
