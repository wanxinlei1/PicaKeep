/// 带字节进度的单文件复制（M1/M4 共用）。
///
/// `File.copy` 在 Linux/Android 上可能走 `sendfile` 零拷贝，但没有进度回调。
/// 需要"当前文件已写 / 总大小"时只能自己分块读写；**不需要进度时调用方必须
/// 继续用 `File.copy`**，不要为了统一而牺牲快路径（077 §8 R5）。
///
/// 默认仍是原实现；`--dart-define=PICA_COPY_KERNEL=kernel` 时切到
/// `copy_kernel.dart` 的 TwinTrack 单文件内核（A/B 用，默认 `legacy`）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'copy_kernel.dart';
import 'log.dart';

/// 每次读写的块大小。
///
/// **2026-10-26（101/512K 实测）翻为 512 KiB —— 推翻了 092 的判决。**
///
/// 092 那轮判 512 KiB 更差（16,867 vs 12,571 ms），但它有**两个混淆变量**：
/// ① 当时并发是 1（Android 恒 1）；② `Uint8List(chunk)` 是**每文件新分配**，
/// 512 KiB × 1070 文件 = 548 MiB 的 memset + GC，而 64 KiB 只有 67 MiB。
///
/// 097 的 2×2 矩阵把两个变量分开了（每格 6 次，位置交替，裸复制 benchmark）：
/// |            | 每文件新分配 | 每 worker 复用 |
/// | 64 KiB     | 2,743 ms     | 2,745 ms       |
/// | 512 KiB    | 2,878 ms     | **1,895 ms**   |
/// 只有「512 KiB + 复用」这一格是快的 —— 收益来自**缓冲区复用**，块大小是附带。
///
/// 真机迁移链路复测（1070 文件 / 602.86 MiB / 4 并发 / profile AOT）：
/// - 64 KiB + 复用：copy 6,662 / 6,458 ms
/// - 512 KiB + 复用：copy 4,953 / 5,019 / 5,069 ms（中位 5,019，比 64 KiB 快 24.7%）
///
/// 结论：**块大小与缓冲分配必须一起看**。单看块大小（092 的错误）会得出相反结论。
///
/// 仍使用固定缓冲区而不是 `openRead()`：不是为了速度，是为了能显式截断目标
/// 并在写完回读长度（见函数末尾的防御性校验），以及能跨文件复用。
const int kCopyChunkBytes = 512 * 1024;

/// **写**切片：每次 `writeFrom` 的最大字节数。
///
/// 读块是 [kCopyChunkBytes]（512 KiB），但写必须按 128 KiB 切片。
///
/// 依据 TwinTrack `copy_worker.dart:270-283`（同一台设备上实测 19 s）：
/// **FUSE 的 `max_write` 通常就是 128 KiB**，一次 `writeFrom` 写 512 KiB 会被
/// 内核拆成 4 个 FUSE 请求，每个都要一次用户态守护进程往返。主动切片后每次
/// `writeFrom` 正好落在一次 FUSE 请求内，少 3/4 的往返。
///
/// MT 也是这个分层：8 KiB 读 / 128 KiB 写缓冲。
const int kCopyWriteChunkBytes =
    int.fromEnvironment('PICA_COPY_WRITE_CHUNK', defaultValue: 0);

/// 单测 seam：非 0 时覆盖 [kCopyChunkBytes]。
///
/// 只给 `test/file_copy_progress_test.dart` 的三档块大小用例用；生产路径不写它。
/// 0 表示"用常量"（见 [effectiveCopyChunkBytes]）。
@visibleForTesting
int debugCopyChunkBytesOverride = 0;

/// 构建期 seam：`--dart-define=PICA_COPY_CHUNK_BYTES=<字节>`，0 表示不覆盖。
///
/// 真机 A/B 用：一次构建只改这一个值，保证"一次只动块大小"这一项。
/// 默认 0，所以常规构建的行为与 [kCopyChunkBytes] 完全一致。
const int _kCopyChunkBytesBuildOverride =
    int.fromEnvironment('PICA_COPY_CHUNK_BYTES', defaultValue: 0);

/// 本次复制实际生效的块大小：单测覆盖 > 构建期覆盖 > 常量。
int effectiveCopyChunkBytes() {
  if (debugCopyChunkBytesOverride > 0) {
    return debugCopyChunkBytesOverride;
  }
  if (_kCopyChunkBytesBuildOverride > 0) {
    return _kCopyChunkBytesBuildOverride;
  }
  return kCopyChunkBytes;
}

// ---------------------------------------------------------------------------
// 094 · 复制热路径两刀：每文件 `flush()`（fsync）与长度校验取样点（fstat）
//
// 两个开关**互相独立**，可任意组合；**位序固定为 (fsync, fstat)**：
// `00` = fsync 关 / fstat 关，`11` = fsync 开 / fstat 开。
//
// 刀 1（fsync）：`flush()` 防的是**设备断电**，不是进程被杀/切后台——后者由内核
// 回写，进程死了数据仍在。本项目用户已确认不需要断电保护，故允许构建期关掉。
// 代价：`fsync` 也是 writeback 错误（ENOSPC / EIO）在删源前**唯一**能返回错误的
// 地方；fsync=0 的构建必须在 cleanup 删源前 `sync` 一次（094 §3 补充风险）。
//
// 刀 2（fstat）：长度校验从 `close()` **之后**的 `File(path).length()`（路径解析 +
// stat）换成 `close()` **之前**的 `output.length()`（句柄 fstat）。语义等价、
// syscall 更少；1070 个文件省 1070 次路径解析。TwinTrack 同款
// （`copy_worker.dart:316-320`，失败回退路径 stat 见 `:147-155`）。
// ---------------------------------------------------------------------------

/// 刀 1 默认值：**0 = 跳过每文件 `flush()`**（094 真机 A/B 翻转，见下）。
///
/// 094 实测（K30i / Android 10 / sdcardfs / profile AOT / 1070 文件 632,143,952 B /
/// 并发 4 / 64 KiB，12 轮块内轮换起始组合，copy 墙钟）：
/// - fstat=0 配对：fsync=0 `6308/6497/6557`（中位 6497）vs fsync=1 `7430/7448/7552`
///   （中位 7448）⇒ **区间不重叠，−951 ms（−12.8%）**；
/// - fstat=1 配对：fsync=0 `6708/6710/6816`（中位 6710）vs fsync=1 `7110/7224/7279`
///   （中位 7224）⇒ **区间不重叠，−514 ms（−7.1%）**。
///
/// 两组配对方向一致且都不重叠 ⇒ 刀 1 收益真实，翻默认 0。
/// **代价与补偿**：`fsync` 是 writeback 错误在删源前唯一能返回错误的地方，所以
/// fsync=0 时 cleanup 删源前必须调一次 [syncCopiedDataToDisk]（迁移引擎已接线）。
/// 断电仍不保护 —— 这是用户明确接受的语义（只要进程被杀/切后台不丢）。
const int kCopyFsyncDefault = 0;

/// 刀 2 默认值：**1 = 用句柄 `output.length()`（fstat）替代路径 stat**。
///
/// 依据是「syscall 更少 + 语义等价」，**不是** A/B（094 §P1 明确：1070 次路径 stat
/// 在噪声量级，n=3 测不出来）。094 A/B 实测正好印证：fstat 在 fsync=0 配对里
/// 慢 213 ms、在 fsync=1 配对里快 224 ms，**符号相反** ⇒ 收益/成本都在噪声内。
const int kCopyFstatDefault = 1;

/// 构建期开关 `--dart-define=PICA_COPY_FSYNC=0|1`（未传 ⇒ 用 [kCopyFsyncDefault]）。
///
/// 用 `String.fromEnvironment` 而不是 `int.fromEnvironment`：后者对非法串静默
/// 给 0（等于悄悄把一次写错的实验记成"刀 1 关"），无法表达"其余一律回落默认"。
/// **默认值只在 [kCopyFsyncDefault] 一处**，这里留空串 ⇒ 回落常量，避免"翻了
/// 常量却忘了翻 define 默认值"这种单测抓不到的静默分叉（094 红→绿时踩到过）。
const String _kCopyFsyncBuildDefine =
    String.fromEnvironment('PICA_COPY_FSYNC', defaultValue: '');

/// 构建期开关 `--dart-define=PICA_COPY_FSTAT=0|1`（未传 ⇒ 用 [kCopyFstatDefault]）。
const String _kCopyFstatBuildDefine =
    String.fromEnvironment('PICA_COPY_FSTAT', defaultValue: '');

/// 解析 0/1 开关：**只**接受 `'0'` / `'1'`，其余（null、空串、`0x1`、`2`、
/// ` 1 `、`true` …）一律回落 [fallback]。
///
/// 不做 `int.tryParse`：`int.tryParse('0x1') == 1`、`int.tryParse(' 1 ') == 1`，
/// 会让写错的 define 变成有效档位（093 并发解析踩过同一个坑）。
int parseCopyHotPathSwitch(String? raw, int fallback) {
  if (raw == '0') {
    return 0;
  }
  if (raw == '1') {
    return 1;
  }
  return fallback;
}

/// 单测 seam：`>= 0` 时覆盖 fsync 开关；`-1` 表示用构建期 define / 默认值。
///
/// 四个组合（00/01/10/11）必须在**同一次** `flutter test` 里跑完，而
/// `String.fromEnvironment` 是编译期常量、测试进程内改不了，所以必须有这层
/// 内存覆盖。生产路径不写它（恒 `-1`）。
@visibleForTesting
int debugCopyFsyncOverride = -1;

/// 单测 seam：`>= 0` 时覆盖 fstat 开关；`-1` 表示用构建期 define / 默认值。
@visibleForTesting
int debugCopyFstatOverride = -1;

/// 本次复制实际生效的 fsync 开关（0/1）：单测覆盖 > 构建期 define > 默认 1。
int effectiveCopyFsyncEnabled() {
  if (debugCopyFsyncOverride >= 0) {
    return debugCopyFsyncOverride;
  }
  return parseCopyHotPathSwitch(_kCopyFsyncBuildDefine, kCopyFsyncDefault);
}

/// 本次复制实际生效的 fstat 开关（0/1）：单测覆盖 > 构建期 define > 默认 0。
int effectiveCopyFstatEnabled() {
  if (debugCopyFstatOverride >= 0) {
    return debugCopyFstatOverride;
  }
  return parseCopyHotPathSwitch(_kCopyFstatBuildDefine, kCopyFstatDefault);
}

/// 组合标识的逐字格式：`fsync=<0|1> fstat=<0|1>`（**位序固定 (fsync, fstat)**）。
String formatCopyHotPathTag(int fsync, int fstat) =>
    'fsync=$fsync fstat=$fstat';

/// 「下载目录迁移结束」行的实验后缀：**非默认组合**才有值（前导一个空格）。
///
/// 默认组合（fsync=1, fstat=0）返回空串 ⇒ 生产日志逐字不变。
/// 存在的理由：APK 的 SHA256 只能证明"四个二进制互不相同"，证明不了设备上装的
/// 是哪一个（093 已有 install 输出误判先例），所以必须让**日志自己说出**档位。
String formatCopyHotPathExperimentSuffix(
    {required int fsync, required int fstat}) {
  if (fsync == kCopyFsyncDefault && fstat == kCopyFstatDefault) {
    return '';
  }
  return ' ${formatCopyHotPathTag(fsync, fstat)}';
}

/// 本次构建的组合后缀（默认组合 = 空串）。
String get copyHotPathExperimentSuffix => formatCopyHotPathExperimentSuffix(
      fsync: effectiveCopyFsyncEnabled(),
      fstat: effectiveCopyFstatEnabled(),
    );

// ---------------------------------------------------------------------------
// 099 · 迁移进度节流降频
// ---------------------------------------------------------------------------
//
// 098 实测：把迁移进度回调**全部短路**，`copy` 墙钟 6,720 → 4,778 ms
// （−1,942 ms，−28.9%，区间不重叠）。回调次数下界约 267 次，单次 5–7 ms。
//
// 完全静默不可接受（用户看不到进度），所以本轮只**调宽阈值**：
// 字节阈值 1 MiB → 4 MiB，时间阈值 100 ms → 250 ms，其余语义全部不变。
//
// 「写完必回调」这条**保留**：否则进度条最后一格永远停在 4 MiB 边界上。

/// 旧阈值（生产默认，逐字不变）：每 ≥1 MiB 或 ≥100 ms 回调一次。
const int kCopyProgressLegacyBytes = 1024 * 1024;
const int kCopyProgressLegacyIntervalMs = 100;

/// 降频阈值：每 ≥4 MiB 或 ≥250 ms 回调一次。
const int kCopyProgressWideBytes = 4 * 1024 * 1024;
const int kCopyProgressWideIntervalMs = 250;

/// 构建期开关 `--dart-define=PICA_PROGRESS_THROTTLE=wide|legacy`。
///
/// 未传 / `legacy` / 任何其它值 ⇒ 走旧阈值（生产逐字不变）。
/// 只认小写 `wide`：写错不会静默变成有效档位（同 093/094 的解析约定）。
const String _kProgressThrottleBuildDefine =
    String.fromEnvironment('PICA_PROGRESS_THROTTLE', defaultValue: '');

/// 单测 seam：非 null 时覆盖节流档位（同一进程内要跑两种模式）。
@visibleForTesting
bool? debugCopyProgressThrottleWideOverride;

/// 本次生效的节流档位是否为 `wide`：单测覆盖 > 构建期 define > 旧阈值。
bool effectiveCopyProgressThrottleWide() {
  final override = debugCopyProgressThrottleWideOverride;
  if (override != null) {
    return override;
  }
  return _kProgressThrottleBuildDefine == 'wide';
}

/// 生效的字节阈值。
int effectiveCopyProgressThrottleBytes() => effectiveCopyProgressThrottleWide()
    ? kCopyProgressWideBytes
    : kCopyProgressLegacyBytes;

/// 生效的时间阈值（毫秒）。
int effectiveCopyProgressThrottleIntervalMs() =>
    effectiveCopyProgressThrottleWide()
        ? kCopyProgressWideIntervalMs
        : kCopyProgressLegacyIntervalMs;

/// 「下载目录迁移结束」行的节流标识：**只有 `wide` 才有值**（前导一个空格）。
///
/// 旧阈值下返回空串 ⇒ 生产日志逐字不变。
String get copyProgressThrottleExperimentSuffix =>
    effectiveCopyProgressThrottleWide() ? ' throttle=wide' : '';

/// 单测 seam：每次真正调用 `onBytes` 时 +1（节流后、跨文件累计）。
///
/// 用它断言「`wide` 确实减少了回调次数」，而不是只断言阈值常量变了。
@visibleForTesting
int debugCopyProgressReportCount = 0;

// ---------------------------------------------------------------------------
// 100 · 小文件走内核 sendfile（`File.copy`）
// ---------------------------------------------------------------------------
//
// 097 g4 实测：`File.copy` 在本机（K30i / sdcardfs / 4 并发）跑 **585 MiB/s**，
// 是 64 KiB 分块的 **2.66 倍**。分块路径每文件固定成本实测 1.60 ms/文件，
// 而 64 KiB 文件的数据时间只有 0.28 ms ⇒ 小文件用分块，85% 是开销。
//
// 数据集实测：<1 MiB 覆盖 **944/1070 个文件（88%）**、**405,277,667 B（64.1% 字节）**。
//
// 取舍：`File.copy` **没有文件内字节进度**，只有「文件完成」级进度。
// 对 <1 MiB 的小文件用户感知不到（一个文件 0.3 ms 就完了）；
// ≥1 MiB 仍走分块，保证大文件进度条不动。

/// 小文件阈值：**严格小于**它的文件走 `File.copy`（sendfile）。
///
/// **3 MiB**（2026-10-26 修订，原 1 MiB）的依据是**单文件复制耗时**，不是覆盖率：
/// - 1 MiB：944/1070 文件（88%）、64.1% 字节，但 1–3 MiB 的分块只要 3–15 ms，
///   进度条根本来不及画，白付 1.6 ms/文件的固定成本；
/// - 3 MiB：约 1030 文件（96%）、约 78% 字节，被排除的约 40 个文件单次 <15 ms；
/// - 8 MiB：67 MiB 那个大文件在 sendfile 下要 300 ms+ 不回调，用户看到的是卡住。
///
/// 3 MiB 是「<15 ms 不可感知」与「≥15 ms 需要进度」的分界。
const int kCopySendfileMaxBytes = 3 * 1024 * 1024;

/// 构建期开关 `--dart-define=PICA_COPY_SENDFILE=0|1`（未传 ⇒ 用 [kCopySendfileDefault]）。
///
/// **默认 1（开启）** —— 2026-10-27 真机 A/B 通过后翻默认。
///
/// 依据（K30i / sdcardfs / profile AOT / 1070 文件 / 602.9 MiB / 4 并发，
/// 各 3 轮）：
///
/// | 组 | copy 墙钟三轮 | 中位 |
/// |---|---|---|
/// | 关（分块） | 4,834 / 3,938 / 4,477 | **4,477 ms** |
/// | **开（sendfile）** | 1,994 / 1,822 / 2,050 | **1,994 ms** |
///
/// **区间不重叠，−2,483 ms（−55.5%）。**
///
/// 正确性：迁移后对 1070 个文件做**全量 md5 比对**（`md5sum -c`）——
/// **1070 OK / 0 FAILED**，内容逐字节一致。
///
/// 为什么收益这么大：`File.copy` 走内核 `sendfile`，把「open + 1070 次
/// read/write + fstat + close」整条用户态链路压成一次内核搬运。111 的分项
/// 插桩显示：open+close+stat+fstat 合计占 copy 墙钟 **25.6%**，read 单次
/// 2.94 ms（512 KiB）—— 这两块 sendfile 全免。
///
/// 安全说明：sendfile 分支**没有**每文件长度校验，但 entry 级 `_verifyCopied`
/// 会比对「文件数 + 总字节」，且本轮已用 md5 全量验证。
/// `onBytes == null` 的既有无条件快路径不受影响（本分支排在它之后）。
///
/// ## 120 一度把默认改成 **0（关闭）**；`6af0187` 起默认是 **1**
///
/// 这段是当时关掉它的依据，留着是为了记住「它为什么一度该关」——
/// 前面那个收益只对 **sdcardfs**（Android ≤10）成立。主力机是 Android 14 /
/// **FUSE**，实测同数据集：
/// - `cp -r`（走 copy_file_range/sendfile）**95.7 s**
/// - TwinTrack 512 KiB 分块 + 128 KiB 写切片 **19 s**
///
/// 即 FUSE 上 sendfile 要绕用户态守护进程，比主动分块写慢 5 倍。
///
/// 之后 `6af0187`（「复制配置回到实测最优：sendfile 开」）按后续实测把常量翻回
/// **1**，所以**现行生效值是 1**（就是本常量）。两件事都成立
/// （sdcardfs 上 sendfile 快一倍、FUSE 上慢 5 倍），缺同会话 A/B 前别再翻默认；
/// 要复测「关」这一档，用 `--dart-define=PICA_COPY_SENDFILE=0`。
const int kCopySendfileDefault = 1;

const String _kCopySendfileBuildDefine =
    String.fromEnvironment('PICA_COPY_SENDFILE', defaultValue: '');

/// 单测 seam：`>= 0` 时覆盖 sendfile 开关；`-1` 表示用构建期 define / 默认值。
@visibleForTesting
int debugCopySendfileOverride = -1;

/// 本次复制是否允许小文件走 `File.copy`。
bool effectiveCopySendfileEnabled() {
  if (debugCopySendfileOverride >= 0) {
    return debugCopySendfileOverride == 1;
  }
  return parseCopyHotPathSwitch(
          _kCopySendfileBuildDefine, kCopySendfileDefault) ==
      1;
}

/// 本次构建的 sendfile 标识：**仅非默认值**才输出。
///
/// 默认（开启）= 空串 ⇒ 生产日志逐字不变；
/// 显式 `--dart-define=PICA_COPY_SENDFILE=0` 时输出 `sendfile=0`，
/// 保证「这一步到底开没开」在日志里可追溯（不能再出现"开了但日志看不出来"）。
String get copySendfileExperimentSuffix =>
    effectiveCopySendfileEnabled() ? '' : ' sendfile=0';

/// 单测 seam：走 `File.copy` 快路径的文件数。
@visibleForTesting
int debugCopySendfileCount = 0;

// ---------------------------------------------------------------------------
// 110 · 预分配（≥1 MiB 先 truncate）
// ---------------------------------------------------------------------------

/// 预分配阈值：**大于等于**它的文件先 `truncate(total)` 再写。
///
/// 1 MiB 的依据同 TwinTrack（`transfer_config.dart:56`）：小于它的文件单次
/// `truncate` 的系统调用成本可能超过写入本身（1000×64 KiB 实测跳过更快）；
/// 大于等于它的文件才值得预分配。
const int kCopyPreallocateMinBytes = 1024 * 1024;

/// 预分配开关：**默认关闭**（110 真机 A/B 否定）。
///
/// ## 为什么默认关
///
/// TwinTrack 用「≥1 MiB 先 `truncate`」并声称有效，但那是**文件管理器场景**
/// （目标最终名直写，不做 staging + rename）。本机同一数据集实测：
///
/// | 配置 | copy 墙钟 |
/// |---|---|
/// | 开预分配 | 4,351 / 5,329 ms |
/// | **关预分配** | **4,016 / 4,339 ms** |
///
/// 关掉反而更快（开的那组有明显更慢的尾部）。可能原因：本数据集 35.9% 字节
/// 落在 1–4 MiB，`truncate` + `setPosition(0)` 两次额外系统调用，而 sdcardfs
/// 上预分配并不保证连续块，收益抵不过成本。
///
/// **保留代码与开关**：换设备/文件系统（f2fs 直写、UFS）可能反转，
/// 用 `--dart-define=PICA_COPY_PREALLOC=1` 复测即可，不必重新实现。
const bool kCopyPreallocateEnabled =
    String.fromEnvironment('PICA_COPY_PREALLOC', defaultValue: '') == '1';

/// 单测 seam：非 null 时覆盖 [kCopyPreallocateEnabled]。
///
/// 编译期常量在测试进程内改不了，所以需要这层内存覆盖来验证「打开时」的行为。
@visibleForTesting
bool? debugCopyPreallocateOverride;

/// 本次复制是否允许预分配。
bool effectiveCopyPreallocateEnabled() {
  final override = debugCopyPreallocateOverride;
  if (override != null) return override;
  return kCopyPreallocateEnabled;
}

/// 单测 seam：实际执行过预分配的文件数。
@visibleForTesting
int debugCopyPreallocateCount = 0;

// ---------------------------------------------------------------------------
// 111 · 单文件复制内部六项分项计时（只诊断，默认不采集）
// ---------------------------------------------------------------------------
//
// 目的：097 benchmark 的裸复制循环只要 1,865 ms，但真机迁移的纯复制约 3,851 ms，
// 差约 1,986 ms 无法归因（match/bytes/rename/verify/通知链都已单独排掉）。
//
// 这六项就是 `copyFileWithProgress` 内部**全部的**系统调用来源：
// `stat`（`source.length()`）、`open`、`read`、`write`、`fstat`、`close`。
// 与 097 g2（裸 bench，账闭合 99%）逐项比，就能看出究竟哪一项在迁移场景下变贵。
//
// 采集只在 `--dart-define=PICA_COPY_PROBE=1` 时开启：`kCopyIoProbeEnabled`
// 是编译期常量，关闭时下列 `if` 全被 tree-shake，热路径零开销。

/// 是否采集单文件复制分项耗时。
const bool kCopyIoProbeEnabled =
    String.fromEnvironment('PICA_COPY_PROBE', defaultValue: '') == '1';

/// 单文件复制内部六项累计（4 worker 的**累加和**，不可当墙钟）。
class CopyIoProbe {
  int statUs = 0;
  int openUs = 0;
  int readUs = 0;
  int writeUs = 0;
  int fstatUs = 0;
  int closeUs = 0;
  int files = 0;
  int readCalls = 0;
  int writeCalls = 0;

  void reset() {
    statUs = 0;
    openUs = 0;
    readUs = 0;
    writeUs = 0;
    fstatUs = 0;
    closeUs = 0;
    files = 0;
    readCalls = 0;
    writeCalls = 0;
  }

  String get suffix {
    if (!kCopyIoProbeEnabled || files == 0) return '';
    String ms(int us) => '${us ~/ 1000}ms';
    return ' copyIo(files=$files '
        'stat=${ms(statUs)} '
        'open=${ms(openUs)} '
        'read=${ms(readUs)}/$readCalls '
        'write=${ms(writeUs)}/$writeCalls '
        'fstat=${ms(fstatUs)} '
        'close=${ms(closeUs)})';
  }
}

/// 生产探针实例（迁移结束行读它拼日志）。
final CopyIoProbe copyIoProbe = CopyIoProbe();

/// 单测 seam：清零。
@visibleForTesting
void debugResetCopyIoProbe() => copyIoProbe.reset();

// ---------------------------------------------------------------------------
// 101 · 复制缓冲区跨文件复用
// ---------------------------------------------------------------------------

/// 复制缓冲区租约：调用方（worker）持有一个，用完 `release` 归还。
///
/// **为什么必须按 worker 独占，而不是全局单例**：
/// 全局单例在**当前** Dart 实现下确实安全 —— 真正的原因是 `IOService` 把
/// `readInto` / `writeFrom` 排成串行队列，执行序是 `A.read→A.write→B.read→B.write`，
/// 不会交错成 `A.read→B.read→A.write`。
///
/// **但这是实现细节，不是语言保证**。一旦有人把这段挪进 isolate、在两次
/// `await` 之间插入 `Future.delayed`/`compute`，或 Dart 调整 IO 调度，就会
/// 变成两个 worker 同时读写同一块内存 —— **静默串写**：长度对、内容错，
/// 而 `_verifyCopied` 只比「文件数 + 总字节」，抓不到。
///
/// 所以这里改成显式的 acquire/release 租约：谁借谁独占，归还后才能给别人。
/// 代价是每个并发 worker 各持一块（4 并发 = 4 × chunk），收益是**不依赖调度细节**。
class CopyBufferLease {
  CopyBufferLease._(this._pool, this.bytes);

  final _CopyBufferPool _pool;
  final Uint8List bytes;
  bool _released = false;

  /// 归还缓冲区。重复调用是 no-op（防止 finally 双归还把它放回池两次）。
  void release() {
    if (_released) return;
    _released = true;
    _pool._return(this);
  }
}

class _CopyBufferPool {
  final List<CopyBufferLease> _idle = <CopyBufferLease>[];

  /// 借一块**本次调用独占**的缓冲区；size 不匹配的旧块直接丢弃。
  CopyBufferLease acquire(int size) {
    while (_idle.isNotEmpty) {
      final lease = _idle.removeLast();
      if (lease.bytes.length == size) {
        lease._released = false;
        return lease;
      }
    }
    debugCopyBufferAllocCount++;
    return CopyBufferLease._(this, Uint8List(size));
  }

  void _return(CopyBufferLease lease) {
    // 上限 8：超过并发上限的闲置块不保留，避免长期驻留大内存。
    if (_idle.length >= 8) return;
    _idle.add(lease);
  }

  void reset() {
    _idle.clear();
    debugCopyBufferAllocCount = 0;
  }
}

final _CopyBufferPool _copyBufferPool = _CopyBufferPool();

/// 单测 seam：缓冲区实际分配次数（复用生效时应远小于文件数）。
@visibleForTesting
int debugCopyBufferAllocCount = 0;

/// 单测 seam：清空池（跨用例必须清，否则上一条用例的大 buffer 会被复用）。
@visibleForTesting
void debugResetCopyBufferPool() {
  _copyBufferPool.reset();
}

/// 单测 seam：当前闲置块数（验证归还真的发生了）。
@visibleForTesting
int get debugCopyBufferIdleCount => _copyBufferPool._idle.length;

/// 单测 seam：`flush()` 真正被执行时 +1（fsync=0 时恒不增）。
@visibleForTesting
int debugCopyFlushCount = 0;

/// 单测 seam：走 `File(path).length()`（路径 stat）时 +1。
@visibleForTesting
int debugCopyPathStatCount = 0;

/// 单测 seam：进入 [copyFileWithProgress] 的次数。
///
/// 098 用它证明「静默进度」实验组**没有**顺手把复制实现换成 `File.copy`：
/// `onBytes == null` 时 `_copyEntity` 会走 `entity.copy()`，那条路径根本不会
/// 进本函数。实验组若该计数为 0，就说明 A/B 混入了第二个变量，数据不可用。
@visibleForTesting
int debugCopyFileWithProgressCalls = 0;

/// 单测 seam：适配层**因缺少 `knownTotal` 而回退 `source.length()`** 的次数。
///
/// 126/P5 的「复制阶段零 stat」只有在这个计数为 0 时才算真的兑现：传了
/// `knownTotal` 却仍 stat 一次，性能回退不会报错，测试也抓不到。
@visibleForTesting
int debugCopySourceStatCount = 0;

/// 单测 seam：真正进入 [copyFileTo] 内核的次数（P5）。
///
/// `debugCopyFileWithProgressCalls` 只证明进了适配层；本计数证明**确实走了
/// kernel 引擎**，而不是在适配层里被 sendfile/legacy 分支接走。
@visibleForTesting
int debugCopyKernelCallCount = 0;

/// 单测 seam：fstat 取样点的注入点（`null` = 真读 `output.length()`）。
///
/// 用来构造两条失败路径：返回**偏小长度**（交叉校验必须炸）、抛异常
/// （必须回退路径 stat，不得直接判失败）。
@visibleForTesting
Future<int> Function(String targetPath)? debugCopyLengthProbe;

/// 测试用：把两个计数清零。
@visibleForTesting
void debugResetCopyHotPathCounters() {
  debugCopyFlushCount = 0;
  debugCopyPathStatCount = 0;
}

/// 单测 seam：记录 [syncCopiedDataToDisk] 被调用的次数（含被跳过的次数）。
@visibleForTesting
int debugCopySyncCallCount = 0;

/// 单测 seam：注入 sync 的执行体（`null` = 真跑 `/system/bin/sync`）。
///
/// 单测机上没有 `/system/bin/sync`，靠它断言"该调时确实调了、不该调时没调"。
@visibleForTesting
Future<void> Function()? debugCopySyncProbe;

/// 094 §3 补充风险：fsync=0 时，在 **cleanup 删源之前** 把脏页推一次。
///
/// 为什么必须有：`fsync` 是 writeback 错误（ENOSPC / EIO）在删源前唯一能返回
/// 错误的地方。长度校验只读 `i_size`（页缓存），看不到磁盘写回失败；而
/// `download_directory_migration.dart:3808-3810` 自己就记了"复制返回不代表数据
/// 真的落盘了"。fsync=0 又不补一次 `sync`，就可能"校验通过、删了源、目标其实
/// 没写进去"。
///
/// 行为：
/// - **fsync=1（默认）⇒ 立即返回 true，不产生任何系统调用**（默认路径零变化）；
/// - fsync=0 且非 Android ⇒ 返回 true（桌面没有这条路径，也没有 `/system/bin/sync`）；
/// - fsync=0 且 Android ⇒ 跑一次 `/system/bin/sync`，失败只记 false，不抛
///   （清理方必须据此保留源，不能把写回失败当成可以删源）。
/// [force] 用于没有逐文件 flush 的独立内核，不能按另一条路径的 fsync 开关跳过。
Future<bool> syncCopiedDataToDisk({bool force = false}) async {
  debugCopySyncCallCount++;
  if (!force && effectiveCopyFsyncEnabled() == 1) {
    return true;
  }
  final probe = debugCopySyncProbe;
  if (probe != null) {
    await probe();
    return true;
  }
  if (!Platform.isAndroid) {
    return true;
  }
  try {
    // 绝对路径优先：`adb shell` 的 `$PATH` 甚至可能为空（同 `_runDf` 的处理）。
    final result = await Process.run('/system/bin/sync', const <String>[]);
    if (result.exitCode == 0) {
      return true;
    }
    final fallback = await Process.run('sync', const <String>[]);
    if (fallback.exitCode != 0) {
      // 静默失败等于"补偿是摆设"：sync 没跑成，脏页可能还没推下去，
      // 而下一步就是删源。必须留痕，便于事后排查。
      LogManager.addLog(
        LogLevel.warning,
        'DownloadMigration',
        '删源前 sync 失败：exit=${fallback.exitCode}（数据可能未完全落盘）',
      );
      return false;
    }
    return true;
  } catch (e) {
    // 同上：异常也必须留痕，不能吞。
    LogManager.addLog(
      LogLevel.warning,
      'DownloadMigration',
      '删源前 sync 异常：$e（数据可能未完全落盘）',
    );
    return false;
  }
}

/// 路径 stat 取样（唯一调用点，便于计数）。
Future<int> _pathLength(String targetPath) {
  debugCopyPathStatCount++;
  return File(targetPath).length();
}

// ---------------------------------------------------------------------------
// P4 · TwinTrack 单文件复制内核（默认关闭，A/B 用）
// ---------------------------------------------------------------------------
//
// 只认小写 `kernel`；未传 / `legacy` / 写错一律走原实现。这样升级后的默认
// 行为、日志与全部既有测试逐字不变，新内核只能被显式打开。

/// 构建期开关 `--dart-define=PICA_COPY_KERNEL=legacy|kernel`。
const String _kCopyKernelBuildDefine =
    String.fromEnvironment('PICA_COPY_KERNEL', defaultValue: 'legacy');

/// 单测 seam：非 null 时覆盖构建期开关（同一测试进程要跑两种引擎）。
@visibleForTesting
bool? debugCopyKernelOverride;

/// Runtime test overrides are isolate-local. The migration adapter keeps these
/// diagnostics on their owning isolate instead of silently dropping them when
/// dispatching normal production copies to a worker.
bool get hasLocalCopyDiagnostics =>
    debugCopyKernelOverride != null ||
    debugCopyChunkBytesOverride > 0 ||
    debugCopyFsyncOverride >= 0 ||
    debugCopyFstatOverride >= 0 ||
    debugCopySendfileOverride >= 0 ||
    debugCopyPreallocateOverride != null ||
    debugCopyLengthProbe != null;

/// 本次复制是否走 [copyFileTo] 内核。
bool effectiveCopyKernelEnabled() {
  final override = debugCopyKernelOverride;
  if (override != null) return override;
  return _kCopyKernelBuildDefine == 'kernel';
}

/// 迁移结束行的引擎标识：默认 `legacy` 不输出任何字段。
String get copyKernelExperimentSuffix =>
    effectiveCopyKernelEnabled() ? ' copyKernel=kernel' : '';

/// 复制 [source] 到 [targetPath]，边写边回调已写字节。
///
/// 这是适配层：保留原有 `knownTotal`、快路径与全部测试 seam，解析
/// `PICA_COPY_*` 后按 [effectiveCopyKernelEnabled] 分派。默认 `legacy`
/// 完全走原实现；`kernel` 只替换单文件读写核心。
///
/// 返回实际写出的字节数。调用方负责保证目标父目录存在。
Future<int> copyFileWithProgress(
  File source,
  String targetPath, {
  void Function(int processedBytes, int totalBytes)? onBytes,

  /// 调用方**已经知道**的源文件大小（来自预扫描）。
  ///
  /// 126：给出它就不再 `await source.length()` —— 每文件省一次 FUSE stat。
  /// 主力机实测单次 stat ≈ 4.85~9 ms，5,816 个文件就是 28~52 秒。
  /// TwinTrack 全程不做这一步：它在扫描阶段就把每个文件大小存进 `FsEntry.size`。
  int? knownTotal,
}) async {
  debugCopyFileWithProgressCalls++;
  // 111：分项计时用一个局部 stopwatch（编译期关闭时为 null，零开销）。
  final ioSw = kCopyIoProbeEnabled ? (Stopwatch()..start()) : null;
  if (kCopyIoProbeEnabled) copyIoProbe.files++;
  final total = knownTotal ?? await _sourceLength(source);
  if (ioSw != null) {
    copyIoProbe.statUs += ioSw.elapsedMicroseconds;
  }
  if (onBytes == null) {
    await source.copy(targetPath);
    return total;
  }
  if (effectiveCopyKernelEnabled()) {
    return _copyFileWithProgressKernel(
      source,
      targetPath,
      total: total,
      onBytes: onBytes,
    );
  }
  return _copyFileWithProgressLegacy(
    source,
    targetPath,
    total: total,
    onBytes: onBytes,
    ioSw: ioSw,
  );
}

/// 源文件大小取样（唯一回退点，便于计数）。
///
/// 只有调用方没传 `knownTotal` 时才会走到这里。计入
/// [debugCopySourceStatCount]，让「复制阶段零 stat」可被测试直接断言。
Future<int> _sourceLength(File source) {
  debugCopySourceStatCount++;
  return source.length();
}

/// 新内核适配：把内核的增量回调换算成既有节流后的 `(processed, total)`。
Future<int> _copyFileWithProgressKernel(
  File source,
  String targetPath, {
  required int total,
  required void Function(int processedBytes, int totalBytes) onBytes,
}) async {
  debugCopyKernelCallCount++;
  final chunkBytes = effectiveCopyChunkBytes();
  final lease = _copyBufferPool.acquire(chunkBytes);
  final throttleBytes = effectiveCopyProgressThrottleBytes();
  final throttleIntervalMs = effectiveCopyProgressThrottleIntervalMs();
  final stopwatch = Stopwatch()..start();
  final kernelMetrics = kCopyIoProbeEnabled ? CopyKernelMetrics() : null;
  var written = 0;
  var lastReportedBytes = 0;
  var lastReportAtMs = 0;
  try {
    final outcome = await copyFileTo(
      source,
      targetPath,
      knownSize: total,
      // 迁移的 `knownTotal` 只用于进度分母，绝不能截断输出：
      // 源在扫描后被追加内容时，内核必须写到真实 EOF（旧实现就是读到 EOF）。
      readToEof: true,
      metrics: kernelMetrics,
      readBlockBytes: chunkBytes,
      readBuffer: lease.bytes,
      // 130 的旧开关 0 表示“整块写”；但新内核按 TwinTrack 默认 128 KiB
      // 切片。显式给出正数时以构建开关为准。
      writeChunkBytes: kCopyWriteChunkBytes > 0
          ? kCopyWriteChunkBytes
          : kCopyKernelWriteChunkBytes,
      preallocate: effectiveCopyPreallocateEnabled(),
      fsync: effectiveCopyFsyncEnabled() == 1,
      fstat: effectiveCopyFstatEnabled() == 1,
      fstatProbe: debugCopyLengthProbe == null
          ? null
          : (_) => debugCopyLengthProbe!(targetPath),
      hooks: CopyKernelHooks(
        onPreallocate: () => debugCopyPreallocateCount++,
        onFlush: () => debugCopyFlushCount++,
        onPathStat: () => debugCopyPathStatCount++,
        onFstatError: (error, _) {
          LogManager.addLog(
            LogLevel.warning,
            'DownloadMigration',
            '写句柄 fstat 失败，回退路径 stat：$error',
          );
        },
      ),
      onBytes: (delta) {
        written += delta;
        final now = stopwatch.elapsedMilliseconds;
        if (written - lastReportedBytes >= throttleBytes ||
            now - lastReportAtMs >= throttleIntervalMs ||
            written >= total) {
          debugCopyProgressReportCount++;
          onBytes(written, total);
          lastReportedBytes = written;
          lastReportAtMs = now;
        }
      },
    );

    // 与旧实现一致：写完但验证失败时也先补一次进度，再由调用方判失败。
    if (written > 0 && lastReportedBytes != written) {
      debugCopyProgressReportCount++;
      onBytes(written, total);
    }
    final failure = outcome.failureReason;
    if (failure != null) {
      throw FileSystemException(failure, targetPath);
    }
    return outcome.writtenBytes;
  } finally {
    if (kernelMetrics != null) {
      copyIoProbe.openUs += kernelMetrics.openUs;
      copyIoProbe.readUs += kernelMetrics.readUs;
      copyIoProbe.readCalls += kernelMetrics.readCalls;
      copyIoProbe.writeUs += kernelMetrics.writeUs;
      copyIoProbe.writeCalls += kernelMetrics.writeCalls;
      copyIoProbe.fstatUs += kernelMetrics.fstatUs;
      copyIoProbe.closeUs += kernelMetrics.closeUs;
    }
    lease.release();
  }
}

/// 旧实现（`PICA_COPY_KERNEL=legacy`，默认）。
///
/// 保留原样是为了让 30+ 条 copy 测试与真机 A/B 的基准完全可复现。新内核稳定
/// 后再整体替换，而不是在默认路径上边改边验。
Future<int> _copyFileWithProgressLegacy(
  File source,
  String targetPath, {
  required int total,
  required void Function(int processedBytes, int totalBytes) onBytes,
  required Stopwatch? ioSw,
}) async {
  // 100：小文件走内核 sendfile（`File.copy`），没有文件内字节进度。
  // 只对 `total < kCopySendfileMaxBytes` 生效，≥1 MiB 仍走下面的分块路径。
  // 必须放在 `onBytes == null` 之后：那条是既有契约，语义与统计都不能被这条抢走。
  if (effectiveCopySendfileEnabled() && total < kCopySendfileMaxBytes) {
    debugCopySendfileCount++;
    await source.copy(targetPath);
    // 文件完成级进度：报一次 `(total, total)`，进度条不会停在 0。
    // 空文件（total == 0）不回调，与既有语义一致。
    if (total > 0) {
      debugCopyProgressReportCount++;
      onBytes(total, total);
    }
    return total;
  }
  final input = await source.open();
  // FileMode.write 会先把目标截断成 0 长度：目标若残留上一次的旧内容，
  // 短源文件复制完不会留下更长残尾（TwinTrack 踩过目标长度翻倍的坑）。
  RandomAccessFile? output;
  // 缓冲区大小必须跟随生效块大小，否则 512 KiB 档实际还是按 64 KiB 读。
  //
  // 101（2026-10-26）：**跨文件复用**，不再每文件 `Uint8List(chunk)`。
  // 097 的 2×2 矩阵证明：512 KiB 每文件新分配时 2,878 ms，复用后 1,895 ms（−34%），
  // 而 64 KiB 复用与否无差别（2,743 vs 2,745）。原因是 `Uint8List` 零初始化：
  // 512 KiB × 1070 文件 = 548 MiB 的 memset + GC，64 KiB 只有 67 MiB。
  // 101：租约式独占 —— 本次调用借到的 buffer **只有本调用能用**，finally 归还。
  // 不能用全局单例：那依赖 Dart IO 队列串行化这个实现细节，换成 isolate 或
  // 在两次 await 之间插入其它异步就会静默串写（长度对、内容错，verify 抓不到）。
  final lease = _copyBufferPool.acquire(effectiveCopyChunkBytes());
  final buffer = lease.bytes;
  final stopwatch = Stopwatch()..start();
  // 两个开关都在进循环前解析一次：热路径里不做重复判断，也保证同一次复制内
  // 不会因为（测试）中途改 seam 而出现"前半段 flush、后半段不 flush"。
  final fsyncEnabled = effectiveCopyFsyncEnabled() == 1;
  final fstatEnabled = effectiveCopyFstatEnabled() == 1;
  // 099：节流阈值同样进循环前解析一次，避免热路径里反复判定。
  final throttleBytes = effectiveCopyProgressThrottleBytes();
  final throttleIntervalMs = effectiveCopyProgressThrottleIntervalMs();
  // fstat 结果只在 `try` 内、`close()` **之前**取；-1 表示"没取到，回退路径 stat"。
  var handleLength = -1;
  var written = 0;
  var lastReportedBytes = 0;
  var lastReportAtMs = 0;
  try {
    if (ioSw != null) ioSw.reset();
    output = await File(targetPath).open(mode: FileMode.write);
    if (ioSw != null) {
      copyIoProbe.openUs += ioSw.elapsedMicroseconds;
    }
    // 110：≥1 MiB 先预分配，再从头写。
    //
    // 依据（TwinTrack 同款，`transfer_config.dart:56` / `copy_worker.dart:238-244`）：
    // 不预分配时，边写边扩容会让文件系统反复分配 block（sdcardfs 上尤其贵）；
    // 先 `truncate(size)` 一次拿到连续空间，后续 write 只管填。
    //
    // **为什么阈值取 1 MiB 而不是所有文件都做**：`truncate` 是独立系统调用，
    // 对小文件（64 KiB）的单次成本可能超过写入本身；TwinTrack 实测
    // 1000×64 KiB 跳过预分配后吞吐明显上升。本数据集最大文件 <4 MiB，
    // 1 MiB 阈值覆盖 126 个文件 / 226.9 MB（35.9% 字节）。
    //
    // **必须 `setPosition(0)`**：`truncate` 后文件指针在末尾（等于 size），
    // 不归零会从末尾开始写，长度直接翻倍（TwinTrack 踩过这个坑）。
    if (effectiveCopyPreallocateEnabled() &&
        total >= kCopyPreallocateMinBytes) {
      debugCopyPreallocateCount++;
      await output.truncate(total);
      await output.setPosition(0);
    }
    while (true) {
      if (ioSw != null) ioSw.reset();
      final read = await input.readInto(buffer);
      if (ioSw != null) {
        copyIoProbe.readUs += ioSw.elapsedMicroseconds;
        copyIoProbe.readCalls++;
      }
      if (read == 0) {
        break;
      }
      if (ioSw != null) ioSw.reset();
      // 120 · **写必须按 128 KiB 切片**（对齐 TwinTrack / MT）。
      //
      // 依据 TwinTrack `copy_worker.dart:270-283`：读 512 KiB 没问题，但
      // **FUSE 的 `max_write` 通常就是 128 KiB**，一次 `writeFrom` 写 512 KiB
      // 会被内核拆成 4 个 FUSE 请求，每个都要一次用户态守护进程往返。
      // 主动切片让每次 writeFrom 正好落在一次 FUSE 请求内。
      //
      // 这是 Android 14（FUSE）上最关键的一处差异：同数据集
      // TwinTrack 19 s、我们 96 s，差别就在这类「每文件固定成本」上。
      // 130：`kCopyWriteChunkBytes <= 0` ⇒ 一次写完（实测最优）。
      // 之前按 TwinTrack 强制 128 KiB 切片，在这台设备上反而更慢：
      // 每次 `writeFrom` 都是一次异步往返，4 次切片 = 4 次往返，
      // 而内核本来就会把一次 512 KiB 写拆成 4 个 FUSE 请求 —— 主动切片只是
      // 把内核的事搬到 Dart 层，多了 3 次消息开销。
      if (kCopyWriteChunkBytes <= 0 || read <= kCopyWriteChunkBytes) {
        await output.writeFrom(buffer, 0, read);
      } else {
        var offset = 0;
        while (offset < read) {
          final remain = read - offset;
          final n =
              remain < kCopyWriteChunkBytes ? remain : kCopyWriteChunkBytes;
          await output.writeFrom(buffer, offset, offset + n);
          offset += n;
        }
      }
      if (ioSw != null) {
        copyIoProbe.writeUs += ioSw.elapsedMicroseconds;
        copyIoProbe.writeCalls++;
      }
      written += read;
      final now = stopwatch.elapsedMilliseconds;
      if (written - lastReportedBytes >= throttleBytes ||
          now - lastReportAtMs >= throttleIntervalMs ||
          written >= total) {
        debugCopyProgressReportCount++;
        onBytes(written, total);
        lastReportedBytes = written;
        lastReportAtMs = now;
      }
    }
    // 顺序不可颠倒：writeFrom… → flush() → length() → close()。
    // 先 length 后 flush 会让"长度已对但数据未落盘"也通过，fstat 的语义就不可解释了。
    if (fsyncEnabled) {
      debugCopyFlushCount++;
      await output.flush();
    }
    if (fstatEnabled) {
      // 取样点必须在 try 内、flush 之后、close 之前：close 在 finally，
      // 之后句柄失效，再取必然 FileSystemException: File closed。
      try {
        final probe = debugCopyLengthProbe;
        if (ioSw != null) ioSw.reset();
        handleLength =
            await (probe == null ? output.length() : probe(targetPath));
        if (ioSw != null) {
          copyIoProbe.fstatUs += ioSw.elapsedMicroseconds;
        }
      } catch (_) {
        // 句柄可能暂时不可用：**回退路径 stat**，不能直接判失败。
        handleLength = -1;
      }
    }
  } finally {
    // 两个句柄都要关，且一个关失败不能吞掉另一个。
    // 去 flush 只是不再显式 fsync，**不是**不关句柄（fd 必须释放）。
    if (ioSw != null) ioSw.reset();
    try {
      await output?.close();
    } finally {
      try {
        await input.close();
      } finally {
        if (ioSw != null) {
          copyIoProbe.closeUs += ioSw.elapsedMicroseconds;
        }
        // 101：无论成功/失败/抛异常，buffer 必须归还，否则池会逐轮泄漏。
        lease.release();
      }
    }
  }
  if (written > 0 && lastReportedBytes != written) {
    debugCopyProgressReportCount++;
    onBytes(written, total);
  }
  // 防御性校验：写路径一旦错位（少写、写飞），宁可在这里炸掉，也不要让上层
  // 把不完整的副本当成迁移成功、随后删掉源文件。
  //
  // `written` 是**唯一权威**：fstat 只做交叉校验，绝不改成"以 fstat 为准"
  // ——那会掩盖 writeFrom 少写（fstat 读的是同一份 i_size）。
  final actual =
      handleLength >= 0 ? handleLength : await _pathLength(targetPath);
  if (actual != written) {
    throw FileSystemException(
      '复制后长度不一致：写出 $written 字节，实际 $actual 字节',
      targetPath,
    );
  }
  return written;
}
