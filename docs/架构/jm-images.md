# 架构 · JM 图片原件与重组

> 已核实范围（2026-11-03）：JM 章节下载、在线整页缓存、本地缺页补图的 GIF 原件和静态图重组边界。本文不覆盖全部阅读器和 JM 网络 API。

## 何时读我

修改 JM 图片下载、重组、输出后缀或动图兼容时读本页。历史准入计算与现场记录见 [JM 保存说明](../jm-download-storage.md) 和 [内存验证记录](../verification/jm-memory-20261012/README.md)。

## 关键契约

- JM 的 GIF 沿用原项目约定：原字节保存，不参与分段倒序；GIF87a/GIF89a 以完整六字节文件头识别，不信任 URL 后缀和响应 Content-Type。单帧 GIF 也直通。
- `JmRecombine.recombine` 与 `recombineToFile` 都先识别 GIF，输出后缀固定 `.gif`；不进入解码、重排、静态 PNG/JPEG 编码和重组执行槽。帧时长、循环次数及帧内容依靠原字节保持。
- GIF 仍受 64 MiB 压缩输入硬上限和取消检查约束；不套用静态 raster 的工作内存估算。此上限不是阅读器播放动画时的内存保证。
- 非 GIF 图片保持原有分段算法。需要重组的非 GIF 多帧图片仍以 `jm-recombine-animation` 明确拒绝，不能转成首帧，也不能直接保存未恢复顺序的图块。无需重组的非 GIF 页仍原样通过。
- JPEG/PNG 保存设置只决定需要重组的静态图输出；不能把 GIF 转成静态图。重组内存档位和已有输出上限不因 GIF 支持而改变。

## 入口与文件所有权

| 入口 | 转换及发布边界 | 扩展名 / 缓存合同 |
| --- | --- | --- |
| `OnlineDownloadManager._downloadJmFile` | 共用 `recombineToFile` 写 staging，`commitDownloadStreamFile` 校验后发布 | 最终文件名取返回后缀；已存在检查及章节扫描均包含 `.gif`，重试只补缺页 |
| `JmPageLoader._produce` | 共用 `recombine`，缓存发布前检查长度与取消 | 按输出字节头生成 `.gif` / `image/gif`；冷/热缓存复用完整原件 |
| `OnlineLocalReadingData._refetchJmPage` | 共用 `recombine`，独立 `.reader-repair-*.pending` 暂存再发布 | 按内容纠正后缀；旧 `.jpg` 缺页可修复为 `.gif`，原占位件不覆盖；章节图片过滤器须收录 `.gif`，避免补图后重开丢页 |

GIF 文件旁路写 staging 前后均检查取消；写入收口后才删除失败/取消的 staging，成功返回后由调用方发布。不得仅让下载器跳过重组，否则在线阅读与本地补图仍会拒绝同一原件。

## 防回归与证据边界

- 文件头旁路只适用于 GIF 约定，不可扩成“遇到任何多帧就原样保存”。动画 WebP/APNG 的逐帧重组和动画编码尚未实现。
- 下载错误中的 `limitStage=decode` 只表示拒绝阶段；区分 `jm-recombine-animation` 与 `jm-recombine-budget`，不能只凭阶段建议调高内存。
- `JmRecombine` 保留完整 GIF；显示使用 SDK 多帧 codec。原字节不变与真实 codec 的帧数、时长、循环、像素检查共同验证未被静态化。
- 2026-11-03 所给现场日志缺原始页格式，不能仅凭 `jm-recombine-animation` 断定是 GIF，更不能把合成用例通过当成该作品已实机修复。

相关测试：`jm_gif_passthrough_test.dart`（格式、输入上限、取消、SDK 多帧）、`jm_download_http_test.dart`（两种保存设置及续传）、`jm_page_loader_test.dart`（缓存）、`online_local_reader_source_test.dart`（缺页补图）、`jm_recombine_limits_test.dart`（静态图及非 GIF 动画拒绝）、`jm_recombine_memory_workflow_test.dart`（串行/预算/清理）。
