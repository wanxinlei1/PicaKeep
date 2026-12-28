# 选择 JM 下载图片保存方式

## GIF 原件与动画边界（2026-11-03）

JM 的 GIF 按实际 `GIF87a` / `GIF89a` 文件头识别，下载、在线整页缓存和本地缺页补图均保留原始字节，输出使用 `.gif`；URL 后缀和 JPEG/PNG 保存设置不会改变 GIF。GIF 不做分段重组，不占重组执行槽，仍受 64 MiB 输入上限与取消约束。需要重组的非 GIF 多帧图片仍明确拒绝，尚未实现逐帧重组和动画编码。详见 [当前图片契约](架构/jm-images.md)。下述 JPEG/PNG 选项针对需要重组的静态图。

2026-11-03 现场日志 `picakeep-log-20261102_235336.txt:119,122,136,137` 的 `jm1480234` 第 1 章第 11 页两次失败均为 `jm-recombine-animation`：960×1350、484,801 bytes、估算 17,570,178 bytes，上限 201,326,592 bytes（192 MiB）。预算已通过，拒绝来自 codec 多帧检查；`limitStage=decode` 不等于内存超限。日志缺原始格式，尚未确认该页是否 GIF，也尚未完成原作品设备复测。

本次修复恢复旧项目 GIF 原样保存约定，并将 URL 后缀判断改为内容判断；同时补齐下载已有文件检查和本地章节列页的 `.gif` 支持。静态图的内存档位、编码参数和非 GIF 动画保护保持原合同。最终七文件串行复验 **111 通过 / 0 失败 / 0 跳过**（110,202 ms），8 个改动 Dart 文件 `dart analyze` 无问题，格式检查与 `git diff --check` 通过；这是专项结果，没有运行全项目测试。

覆盖 GIF87a/GIF89a、两种保存设置、错标 URL/查询参数、SDK 多帧/时长/循环/像素、64 MiB 边界、取消、缺页重试、在线冷热缓存与本地 GIF 补图后重新列页。首次本地夹具把百分之一秒误当毫秒，修正后又验证出列页遗漏 GIF；补齐产品过滤器后复验通过。原始事件与逐文件统计为本机验证产物 [JSONL](verification/jm-memory-20261012/gif-compatibility-20261103.jsonl)、[统计](verification/jm-memory-20261012/gif-compatibility-20261103.summary.json)；既有 `docs/verification/**` 忽略规则不变，本文保留可追溯的测试命令和数量。现场复测状态见根目录 `交接待办.md` 第 57 条。

复验命令：`flutter test --no-pub --machine --concurrency=1 test/jm_gif_passthrough_test.dart test/jm_recombine_limits_test.dart test/jm_recombine_memory_workflow_test.dart test/jm_download_http_test.dart test/jm_page_loader_test.dart test/online_local_reader_source_test.dart test/jm_recombine_memory_limit_admission_test.dart`。各文件分别为 9 / 13 / 17 / 23 / 15 / 24 / 10 项。未构建、安装或进行原作品实机验证。

## 静态图保存选项

在“设置 → 下载 → JM 下载图片保存方式”选择。默认使用“原项目方式：JPEG（质量 100）”（与旧版 PicaKeep 的 PNG 默认不同）；更看重无损/透明度时可选择“无损 PNG”。两种方式保持原图尺寸、使用同一块倒序算法和安全内存上限。JPEG质量100仍有损，通常体积更小，但不保证每张图都更小；JPEG不能保留透明度。已保存过选择的用户保持原值，默认变更不会静默改写已有选择。

| 选项 | 需要重排的图片 | 文件名 | 生效范围 |
| --- | --- | --- | --- |
| 原项目方式（默认） | 同一完整RGBA重排，JPEG质量100、YUV444编码 | `1.jpg`、`2.jpg`… | 新建下载任务 |
| 无损 PNG | Flutter解码后的完整RGBA按行重排，PNG无损编码 | `1.png`、`2.png`… | 新建下载任务 |

任务在入队时固定选择，写入下载队列，重启/重试/补充同一未完成任务都保留该选择。没有新字段的旧队列继续PNG。已保存文件不转换；设置默认变更不会改写已完成任务或旧队列；变更设置不会重命名或改写旧下载元数据、已完成页或检查点。封面和无需重排的页仍保存原始字节和原始格式。在线reader及阅读缓存不读取下载设置，默认恢复仍为无损PNG。

## 保存方式与阅读方式分开选择

下载中的“原项目方式”只对应 JPEG100/YUV444 保存格式，不会切换阅读器。2026-10-13 已核实旧“严格原尺寸”仍使用新增整图管线，并不等于原项目完整读取策略；现将此档位接回原项目 SDK 加载、显示、缓存及预载策略，并改名为“原项目方式（原尺寸）”。旧设置值直接沿用，无需重新选择或重新下载。

阅读时在“图片显示”选择“清晰优先”，再在“清晰优先·图片加载方式”选择“原项目方式（原尺寸）”。已下载文件直接经 `ImmutableBuffer.fromFilePath` 交给 SDK 原尺寸解码；连续、单页及双页使用普通 SDK 图片组件，不进入预览池或新增整图预算。另一个“安全整图显示”选项保留有界整图管线，预览优先也保持独立策略。详见[此次修正及验证](verification/jm-reader-original-20261013/README.md)、[真实作品复验清单](verification/jm-reader-original-20261013/manual-checklist.md)。

## 原项目核验

原项目为只读的`D:/Flutter_Projucts/PicaComic_初始/PicaComic`。其`lib/foundation/image_loader/image_recombine.dart`在`num>1`时以`image.decodeImage`解码、倒序复制图块，最终调用`image.encodeJpg(desImg)`；该项目锁定`image 4.1.0`，本机对应库`encodeJpg`默认`quality=100`、`JpegChroma.yuv444`。`num<=1`直接返回原始字节。

旧`ImageManager.getJmImage`传入原缓存savePath，记录的类型仍来自原HTTP响应，因此旧扩展名可能与JPEG内容不同。本次只复用已核实的JPEG编码意图，输出使用实际`.jpg`；没有恢复旧格式错标，也没有采用旧WebP解码器。当前项目此前改用Flutter codec消除WebP解码越界，并用PNG避免再次有损编码；新选择共用这一已修复的解码/重排链。

## 验证和限制

主代理串行运行六文件组合，`docs/verification/round19-058-065/jm-storage-encoding-acceptance-test.log`最终22秒、74项通过。该组合包含JM真实编码/HTTP/reader、设置保存与备份，以及相关既有设置回归，不能将74项全部归为新选项。

- 合成真实PNG按十块带余数倒序；PNG逐像素精确，小图JPEG结果与显式质量100/YUV444编码同字节，解码尺寸相同。
- 真实loopback下载写`.png`/`.jpg`且内容可用对应解码器解码；入队后改变设置、冷启动重读仍保持task快照；旧队列缺字段仍PNG；重复下载不改既有文件。
- 实际设置页选择、settings文件/SharedPreferences重读、保存失败回滚、同版本备份导入和旧包保留已有选择均通过。
- 2026-10-12晚追加修复：两方式共用串行解码和有界重排，PNG逐行无损编码、大JPEG采用8行条带和restart marker，仍为质量100/YUV444。小图保留原JPEG字节，大图与旧整幅JPEG的完整解码像素相同，码流可不同。精确处理原编码库多写的填充，现有Flutter及package:image解码器均已验证。
- 压缩输入64MiB/重排工作128MiB上限保持，不缩小原件。用户报告的585520 bytes、2083×3052在两方式下均已通过真实解码、完整像素及下载续传自动化；更大或编码输出超预算的图片仍可明确拒绝。详见[内存修复记录](verification/jm-memory-20261012/README.md)，原作品、设备内存与实际体积仍需现场复验。

测试使用临时目录、中性合成图片与本地HTTP，没有使用用户账号、原作品或真实站点。真实图片体积与设备效果仍需现场验证；最初74项阶段未构建安装。2026-10-12 21:41 的内存修复 debug APK 属于历史快照；之后用户要求仅分析，2026-10-13 的阅读策略修正没有打包或安装。原项目保持只读。

## 2026-10-18 053 追加：重组准入口径与流式落盘

- JM 重组准入改为 `working = max(decode, encode)`：`decode = 2E + 8P + max(2P, min(32 MiB, 4P)) + 1 MiB`；PNG 输出容量采用 zlib `deflateBound` 硬上界并只计一次；JPEG 输出容量以 3000×3600 不透明噪声实测（44,342,356 bytes，4.11 B/px）标定为 `4.5P + 1 MiB`，准入与编码器共用同一个 cap。
- 下载路径不再把整幅编码结果放内存：worker 直接编码进显式 staging 文件，主 isolate 用计数限额 sink 校验后 `commitDownloadStreamFile` 原子改名；失败/取消删除 staging，`segments <= 1` 直通保留原扩展名。
- 3000×3600（E=1,939,432）在文件输出的两种保存方式下 `working` 均为 124,881,872，低于 128 MiB；PNG 内存输出为 134,117,464（仅余 100,264 bytes）。因 JPEG 硬上限标定到 49,648,576，10.8 MP 的**内存 JPEG** 变体不再准入（估计 140,678,800）；生产阅读固定 PNG、下载固定文件输出，均不受影响。
- 64 MiB 输入 / 128 MiB 工作上限未改；未缩放、未降画质。历史结论不改，此段为 2026-10-18 执行 053 的追加记录。

## 2026-10-18 056 追加：重排工作上限可在设置中选 128 / 192 / 256 MiB

- 「设置 → 下载 → 禁漫 (jm) 网络 → JM 图片重组内存上限」提供三档，默认 128 MiB（与 053 前的写死值一致）；下载按任务入队时快照，在线阅读与本地缺页补图按当前设置实时生效。已缓存页不重拼。
- 调度器 memory budget 固定 256 MiB，所选档位只作为本次准入/执行槽 reservation；64 MiB 压缩输入与 128 MiB 输出仍是独立硬上限，不随此设置改变。
- 升到 192/256 只放宽准入，不缩放、不降画质，也不承诺低端机一定不 OOM；显示层纹理上传前的峰值不在本设置覆盖范围。
