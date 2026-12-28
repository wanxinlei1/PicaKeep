import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

// 只借 `measureDirectory`：本文件已有同义的 `downloadDatabaseRowCount` /
// `_summarizeDirectory`，不重复引入，避免同名字面量互相遮蔽。
import 'download_migration_engine.dart' as migration_engine
    show measureDirectory;
import 'file_copy_progress.dart';
import 'log.dart';
import 'migration_fast_copy.dart';
import 'migration_background_io.dart';
import 'migration_file_cleanup.dart';
import 'windows_rename_retry.dart';

/// 下载目录迁移里使用的数据库文件名。
const String kDownloadDatabaseFileName = 'download.db';

/// 下载根的**系统相册扫描隔离标记**（080 P2）。
///
/// Android 的 MediaScanner 看到目录里有 `.nomedia` 就跳过整棵子树 —— 下载内容
/// 是 App 自己的本地库，默认不该进系统相册（用户真机截图：迁移到公共存储后
/// 「相册」500% CPU、「媒体」120%）。
///
/// 常量放在本文件而不是 `.nomedia` 控制器里：`downloadEntriesState` /
/// `hasMigratableDownloadContent` 要排除它，而这两个函数是本文件的纯 IO 面，
/// 不应该为了一个文件名去 import SharedPreferences/PlatformChannel。
const String kNoMediaFileName = '.nomedia';

/// 整目录 rename 快路径与「真实下载库」之间的生命周期接缝（085 B4）。
///
/// 为什么需要它：整目录快路径必须在目标目录被整体搬走前**关闭**活动库
/// （`downloadManager.dispose()`），搬完再**重开**（`init()`）。这两个动作是
/// 全局单例，而 `DownloadManager.init()` 在 `settings[22]` 为空时会走
/// `path_provider`（`download.dart:190-195`），纯目录单测里跑不起来。
///
/// 生产实现由 `DownloadManager` 构造时注册（`download.dart`）；测试注入假实现，
/// 于是「快路径关库 / 失败重开 / 第 4 步回滚」都能在临时目录上断言。
abstract interface class DownloadManagerLifecycle {
  Future<void> init();

  void dispose();

  /// 当前活动库指向的下载根（未初始化时为 null）。
  String? get path;
}

/// Optional production capability: drain passive database operations before
/// closing the active connection, and resume them after the migration reopens it.
/// Lifecycle [DownloadManagerLifecycle.init] remains the controlled reopen path.
abstract interface class DownloadManagerMigrationSuspension {
  Future<void Function()> suspendMigrationReads();
}

/// 默认实现由 `download.dart` 注册（转发 `DownloadManager`）。
///
/// 为 null 时整目录快路径**不启用**（abort `no_lifecycle`），而不是冒险在
/// 未知库状态下搬目录 —— 宁可慢一点走逐条目。
///
/// 生产由 `DownloadManager` 构造/`init()` 注册；测试直接注入假实现。
DownloadManagerLifecycle? downloadManagerLifecycle;

/// 整目录第 4 步回滚要把 `settings[22]` 写回旧根，再 `init()`（081 §5.3）。
///
/// 顺序不能反：先写 settings 再 rename，`init()` 会在已被搬走的 `to` 上新建
/// 空库。本文件刻意不 import `base.dart`（纯 IO 面），生产实现由
/// `download.dart` 注册；为 null 时快路径不启用（abort `no_settings_writer`）。
Future<void> Function(String path)? debugDownloadMigrationWriteDownloadRoot;

/// 整目录 rename 崩溃自愈 marker 的 SharedPreferences 键（085 B5）。
const String kDownloadMigrationWholeRenamePrefsKey =
    'download_migration_whole_rename';

/// 整目录 rename 的崩溃自愈 marker（085 B5）。
///
/// [step] 语义：marker 写在第 2/3/4/5 步**开始之前**。崩溃后按它判断进度：
/// - `2`：`to` 可能已被改名成 `to.__picakeep_partial__`，源还完整；
/// - `3`：核心 rename 可能已完成（`to` 存在、`from` 消失）；
/// - `4`：活动库可能已/正在从备份归位；
/// - `5`：活动库已归位，`backup/` 里可能还留着 `.nomedia`。
///
/// marker 只放**路径与步骤号**，不放文件内容；读点固定在
/// `DownloadManager.init()` 之前（`download.dart`），因为那是本进程第一次
/// 打开活动库的地方。
class DownloadWholeRenameMarker {
  const DownloadWholeRenameMarker({
    required this.from,
    required this.to,
    required this.backup,
    required this.step,
  });

  final String from;
  final String to;
  final String backup;
  final int step;

  Map<String, Object?> toJson() => <String, Object?>{
        'from': from,
        'to': to,
        'backup': backup,
        'step': step,
      };

  /// 解析持久化的 marker；坏数据返回 null（调用方会把它清掉）。
  static DownloadWholeRenameMarker? tryParse(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return null;
      }
      final from = decoded['from']?.toString().trim() ?? '';
      final to = decoded['to']?.toString().trim() ?? '';
      final backup = decoded['backup']?.toString().trim() ?? '';
      final step = int.tryParse(decoded['step']?.toString() ?? '') ?? 0;
      if (from.isEmpty || to.isEmpty || backup.isEmpty) {
        return null;
      }
      if (step < 2 || step > 5) {
        return null;
      }
      return DownloadWholeRenameMarker(
        from: from,
        to: to,
        backup: backup,
        step: step,
      );
    } catch (_) {
      return null;
    }
  }

  /// 只出 basename 的一行（080 R6：日志不写完整用户路径）。
  String toLogLine() =>
      'step=$step from=${p.basename(from)} to=${p.basename(to)} '
      'backup=${p.basename(backup)}';
}

/// 下载库的自动备份文件名（`download.db.bak-<时间戳>[-N]`，085 B7）。
///
/// 它不是作品条目：迁移时若当成作品搬走，既会出现在进度里，也会让下一次
/// 整目录快路径的目标前置条件（只含 `.nomedia` / `download.db` / `.bak-*`）
/// 被误判。与 `.nomedia`、`download.db` 同级处理。
bool _isDownloadDatabaseBackupName(String name) =>
    name.startsWith('$kDownloadDatabaseFileName.bak-');

/// 库的辅助文件（WAL / SHM / journal / seed 半成品）：不是漫画内容。
///
/// P12 文件级快路径明确把它们排除在复制之外；三态判定与“是否还有内容”
/// 也必须用同一口径，否则快路径成功后源根只剩一个 `-wal`，会永远被判 pending。
bool _isDownloadDatabaseAuxName(String name) =>
    name == '$kDownloadDatabaseFileName-wal' ||
    name == '$kDownloadDatabaseFileName-shm' ||
    name == '$kDownloadDatabaseFileName-journal' ||
    name == '$kDownloadDatabaseFileName.part';

/// 一次 rename 失败的诊断快照（080 P1）。
///
/// 只在**低存储模式**（`deleteSourceAsWeGo == true`）里可能产生：默认模式全程
/// 复制、根本不调 `rename`，所以默认模式永远没有 rename errno。
class DownloadRenameFailure {
  const DownloadRenameFailure({
    required this.errorCode,
    required this.message,
    required this.from,
    required this.to,
    required this.entityType,
  });

  /// `FileSystemException.osError?.errorCode`；拿不到时为 null。
  final int? errorCode;

  /// `osError?.message`（拿不到时退回 `FileSystemException.message`）。
  final String message;

  /// 源条目全路径。**仅内存 seam 用，不得写日志**（080 R6）。
  final String from;

  /// 目标全路径。**仅内存 seam 用，不得写日志**。
  final String to;

  /// `'file'` / `'directory'` / `'other'`。
  final String entityType;

  /// errno 归类标签。
  ///
  /// 按 POSIX/Linux 语义解释（Android 走的就是这套）：`EXDEV=18`、`EPERM=1`、
  /// `EACCES=13`。Windows 的 `OSError.errorCode` 是另一套编号，这里**不解释**，
  /// 一律落到"其他"。
  String get label => switch (errorCode) {
        18 => 'EXDEV',
        1 => 'EPERM',
        13 => 'EACCES',
        _ => '其他',
      };

  /// 日志安全的一行：**只出 basename**，不出完整用户路径（080 R6）。
  String toLogLine() => 'errno=${errorCode ?? '?'}($label) '
      'message=$message from=${p.basename(from)} to=${p.basename(to)} '
      'type=$entityType';
}

/// 下载目录迁移的 rename 诊断（080 P1）。
///
/// 回答"同盘为什么走复制"这个问题：默认模式（`mode=copy`）压根不调 rename，
/// 所以"同盘仍复制"是**设计**；只有低存储模式（`mode=move`）才可能 rename
/// 失败并回退到复制 + 删源，那时才有 errno 可看。
class DownloadRenameDiagnostics {
  DownloadRenameDiagnostics();

  /// `'copy'`（默认，`_copyThenCleanUp`）或 `'move'`（低存储，`_moveEntryByEntry`）。
  String mode = 'copy';

  int renameSucceeded = 0;
  int exdev = 0;
  int eperm = 0;
  int eacces = 0;
  int other = 0;
  DownloadRenameFailure? lastFailure;

  /// 进入 copy 回退的次数（082 P2）。
  ///
  /// 只有低存储模式的 `_moveEntity` 在 rename 失败后才会有；默认模式全程复制，
  /// 不计入这里（那是主路径，不是"回退"）。
  int copyFallbacks = 0;

  /// 因空间不足 / 未知而**禁止** copy 回退的次数（082 P0）。
  int copyFallbackBlocked = 0;

  /// copy 回退后「文件数 + 总字节」校验失败的次数（082 P1）。
  int copyVerifyFailures = 0;

  /// 空壳次数：源非空、目标 0 文件（082 P3）。
  int emptyTargets = 0;

  /// P12：本次是否走了文件级快路径。
  bool fastCopyUsed = false;

  /// 快路径实际成功的文件数 / 字节数（日志自证用）。
  int fastCopyFiles = 0;
  int fastCopyBytes = 0;

  /// 快路径本次是否复用了入口预扫的清单（true = 没有第二趟遍历 / 第二遍 stat）。
  bool fastCopyPlanReused = false;

  /// Actual execution queue mode reported by the file-copy result.
  bool fastCopyDirectorySpread = false;

  /// 本次是否真的用一次整目录 rename 完成了迁移（081 P1）。
  bool wholeDirectoryRenamed = false;

  /// 进入整目录快路径的次数（前置条件全过、已关库）。
  int wholeDirectoryRenameAttempts = 0;

  /// 整目录快路径在 rename / 归位阶段失败的次数（不含前置条件不满足）。
  int wholeDirectoryRenameFailures = 0;

  /// 整目录快路径本次放弃的原因（`target_not_empty` / `rename_failed` …）。
  String? wholeDirectoryRenameAbortReason;

  int get renameFailed => exdev + eperm + eacces + other;

  void reset() {
    mode = 'copy';
    renameSucceeded = 0;
    exdev = 0;
    eperm = 0;
    eacces = 0;
    other = 0;
    lastFailure = null;
    // 082 P2（085 B8 同款问题）：这 4 个字段必须一起清，否则跨用例/跨轮累加。
    copyFallbacks = 0;
    copyFallbackBlocked = 0;
    copyVerifyFailures = 0;
    emptyTargets = 0;
    // P12：快路径计数同样必须跨轮清零。
    fastCopyUsed = false;
    fastCopyFiles = 0;
    fastCopyBytes = 0;
    fastCopyPlanReused = false;
    fastCopyDirectorySpread = false;
    // 081 P1（085 B8）：整目录这 4 个字段同理，跨轮残留会污染验收。
    wholeDirectoryRenamed = false;
    wholeDirectoryRenameAttempts = 0;
    wholeDirectoryRenameFailures = 0;
    wholeDirectoryRenameAbortReason = null;
  }

  void recordSuccess() => renameSucceeded++;

  void recordFailure(DownloadRenameFailure failure) {
    lastFailure = failure;
    switch (failure.errorCode) {
      case 18:
        exdev++;
      case 1:
        eperm++;
      case 13:
        eacces++;
      default:
        other++;
    }
  }

  /// 进入了一次真正的 copy 回退（rename 失败后开始复制）。
  void recordCopyFallback() => copyFallbacks++;

  /// 因 `allowCopyFallback == false` 拒绝回退（源保留）。
  void recordCopyFallbackBlocked() => copyFallbackBlocked++;

  /// 复制后的完整性校验失败（源保留）。
  void recordCopyVerifyFailure() => copyVerifyFailures++;

  /// 源非空、目标 0 文件（空壳）。
  void recordEmptyTarget() => emptyTargets++;

  /// 前置条件不满足：本次不尝试整目录（`copy_mode` / `target_not_empty` …）。
  void recordWholeDirectoryRenameAbort(String reason) {
    wholeDirectoryRenameAbortReason = reason;
  }

  /// 前置条件全过、开始关库搬目录。
  void recordWholeDirectoryRenameAttempt() => wholeDirectoryRenameAttempts++;

  /// 整目录路径成功完成（内容、活动库、`.nomedia` 全部归位）。
  void recordWholeDirectoryRenameSuccess() {
    wholeDirectoryRenamed = true;
    wholeDirectoryRenameAbortReason = 'ok';
  }

  /// 已开始整目录（已关库）但某一步失败，最终回退逐条目或回滚。
  void recordWholeDirectoryRenameFailure(String reason) {
    wholeDirectoryRenameFailures++;
    wholeDirectoryRenameAbortReason = reason;
  }

  /// 081 P1：整目录维度的汇总后缀。
  ///
  /// 与 082 的 [copySafetySuffix] 拼在同一行：`wholeDir=…` 在前、`copy=…` 在后
  /// （085 D4）。copy 模式也要带 —— 用户最常见的路径必须能一眼看出
  /// 「这次没走整目录」以及原因。
  String get wholeDirectorySuffix =>
      '；wholeDir=${wholeDirectoryRenamed ? 'yes' : 'no'}'
      '；wholeDirReason=${wholeDirectoryRenameAbortReason ?? (wholeDirectoryRenamed ? 'ok' : 'not_attempted')}';

  /// 082 P2：copy 回退维度的汇总后缀。
  ///
  /// **copy / move 两个分支都要带**：默认模式（copy）才是用户最常跑的路径，
  /// 只在 move 分支加会让最常见的场景永远看不到这几个计数。
  String get copySafetySuffix => '；copy=$copyFallbacks '
      'blocked=$copyFallbackBlocked '
      'verifyFail=$copyVerifyFailures '
      'empty=$emptyTargets';

  /// P12：文件级快路径自证标记。只有真的走了快路径才出现，旧条目级日志
  /// 逐字不变。
  ///
  /// `plan=reused` 表示本次的复制清单来自入口预扫（没有第二趟遍历 + 第二遍
  /// stat）；`plan=scan` 是快路径自己扫的（预扫超预算 / 读失败时的回退）。
  String get fastCopySuffix => fastCopyUsed
      ? '；fast=on files=$fastCopyFiles bytes=$fastCopyBytes'
          ' plan=${fastCopyPlanReused ? 'reused' : 'scan'}'
          ' queue=${fastCopyDirectorySpread ? 'parent' : 'flat'}'
          '$fastCopyConfigSuffix'
      : '';

  /// 日志/回写用的汇总，**不含任何完整路径**。
  ///
  /// copy 模式刻意不提"rename 失败"：这条路径没有 rename，写失败会误导诊断
  /// （080 P1-5 的验收项）。
  String get summary =>
      (mode == 'move'
          ? 'mode=move；rename 成功 $renameSucceeded / EXDEV $exdev / '
              'EPERM $eperm / EACCES $eacces / 其他 $other'
              '${lastFailure == null ? '' : '；最后失败：${lastFailure!.toLogLine()}'}'
          : 'mode=copy；默认模式全程复制、未调用 rename（同盘仍复制是设计，'
              '与 rename 成败无关）') +
      wholeDirectorySuffix +
      copySafetySuffix +
      fastCopySuffix +
      // 093 并发标定：**仅**构建期 define 命中 1..8 时非空。未传 define 的
      // 常规构建里这一段是空串，「下载目录迁移结束」整行逐字不变。
      migrationConcurrencyExperimentSuffix +
      // 094 复制热路径两刀：**仅**非默认组合（fsync=1, fstat=0 之外）时非空。
      // 默认组合返回空串 ⇒ 生产日志逐字不变。放在最后，紧贴耗时之前。
      copyHotPathExperimentSuffix +
      // 098 进度回调实验：**仅** `PICA_MIGRATION_SILENT_PROGRESS=1` 时非空。
      // 默认构建返回空串 ⇒ 该行逐字不变。
      migrationSilentProgressExperimentSuffix +
      // 099 进度节流降频：**仅** `PICA_PROGRESS_THROTTLE=wide` 时非空。
      // 旧阈值（生产默认）返回空串 ⇒ 该行逐字不变。
      copyProgressThrottleExperimentSuffix +
      // 100 小文件 sendfile：**仅** `PICA_COPY_SENDFILE=0`（关闭）时非空。
      // 默认开启返回空串 ⇒ 该行逐字不变。
      copySendfileExperimentSuffix +
      // P4 单文件内核：**仅** `PICA_COPY_KERNEL=kernel` 时非空。
      // 默认 `legacy` 返回空串 ⇒ 该行逐字不变。
      copyKernelExperimentSuffix;
}

/// 生产诊断实例：迁移内部写、controller/测试读。
final DownloadRenameDiagnostics downloadRenameDiagnostics =
    DownloadRenameDiagnostics();

/// 080 P1 的测试 seam：最近一次 rename 失败（内存里带完整路径，**不得写日志**）。
@visibleForTesting
DownloadRenameFailure? get debugLastRenameFailure =>
    downloadRenameDiagnostics.lastFailure;

/// 080 P1：把诊断计数清零（测试用；生产每次 `migrateDownloadEntries` 开始也清）。
@visibleForTesting
void debugResetRenameDiagnostics() => downloadRenameDiagnostics.reset();

/// 092 步骤 2：迁移分段耗时探针。
///
/// 回答"时间花在哪一段"，替代靠体感猜（090 之后最快的整目录路径也只有
/// `wholeDir` 一个布尔，看不出复制、校验、删源各占多少）。分五段：
///
/// - `scan`：入口条目列举 + [_scanAndOrderBySizeDescending] 真实扫描；
/// - `copy`：`_copyThenCleanUp` / `_moveEntryByEntry` 的复制/搬移主体
///   （**含**其中调用的 `verify`，即 verify 是 copy 的子集，不重复扣除）；
/// - `verify`：[_verifyCopied] 与 [_entityMatches] 的累计耗时与调用次数；
/// - `cleanup`：默认模式的删源阶段（cleanWorker）。
///   move 模式边搬边删，删源含在 copy 里，这里是 0；
/// - `db`：controller 的 seed 前置 + [_finishMigrationResult] 的库闸门。
///
/// ## 为什么不进字节循环
///
/// 只在**条目边界**读一次 `Stopwatch.elapsed`（复用一个实例，`reset` 后重开）。
/// 每个文件每块都读一次时钟会让计时本身变成开销，而且要跨 `await` 拿不到
/// 稳定的差值。拼接也只发生在 [suffix]，一遍 `StringBuffer`，不在热路径。
///
/// ## 并发口径
///
/// 1–4 个 worker 共享一个实例，累加全部发生在**同步段**（`await` 之间无抢占，
/// 与 `processedBytes` 的累加方式一致），所以不会丢计数。代价是墙上时间可能
/// **大于**总耗时：多 worker 并行时各条目的窗口互相重叠，`copy` 是"各条目
/// 耗时之和"而不是"从开始到结束"。这正是我们想要的归因（哪一段最贵），
/// 但不要拿它反推总时长。
class DownloadMigrationTimingProbe {
  DownloadMigrationTimingProbe();

  /// 106：条目级四段计时只在传 `PICA_ENTRY_PROBE=1` 时输出。
  /// 采集本身开销极小（`Stopwatch` 在条目边界，不是字节循环），默认也采，
  /// 只是不拼进日志 —— 这样临时加 define 就能看数，不用重编采集代码。
  static const bool kEntryProbeEnabled =
      String.fromEnvironment('PICA_ENTRY_PROBE', defaultValue: '') == '1';

  int scanMicros = 0;
  int copyMicros = 0;
  int verifyMicros = 0;
  int verifyCalls = 0;
  int cleanupMicros = 0;
  int dbMicros = 0;

  // ---------------------------------------------------------------------------
  // 106 · 条目级四段计时（只在 `PICA_ENTRY_PROBE=1` 时累计与输出）
  // ---------------------------------------------------------------------------
  //
  // 目的：097 benchmark 的裸复制是 1,865 ms，真机迁移 copy 墙钟约 4,600 ms，
  // 差 2,700+ ms 未归因，已知项只能解释约 1,400 ms。
  //
  // 这四段覆盖 `copyWorker` 里**除了读写字节之外**的全部工作：
  // - `match`  `_entityMatches`（复制前判目标是否已到位，可能递归两棵树）
  // - `bytes`  `_entityBytes`（算条目总字节，只为进度条）
  // - `entity` `_copyEntity`（整个条目的复制，含逐文件读写与 rename）
  // - `rename` `_renameTo`（staging → 最终名）
  //
  // **不可相加**：`entity` 包含 `rename`，`rename` 又包含全部文件复制。
  int entryMatchMicros = 0;
  int entryMatchCalls = 0;
  int entryBytesMicros = 0;
  int entryBytesCalls = 0;
  int entryEntityMicros = 0;
  int entryEntityCalls = 0;
  int entryRenameMicros = 0;
  int entryRenameCalls = 0;

  void recordEntryMatch(Duration elapsed) {
    entryMatchMicros += elapsed.inMicroseconds;
    entryMatchCalls++;
  }

  void recordEntryBytes(Duration elapsed) {
    entryBytesMicros += elapsed.inMicroseconds;
    entryBytesCalls++;
  }

  void recordEntryEntity(Duration elapsed) {
    entryEntityMicros += elapsed.inMicroseconds;
    entryEntityCalls++;
  }

  void recordEntryRename(Duration elapsed) {
    entryRenameMicros += elapsed.inMicroseconds;
    entryRenameCalls++;
  }

  /// 跨轮必须清零：controller 每次 `start()` 开头调 [reset]，否则上一轮或上一个
  /// 用例的耗时会累加进来（085 B8 的同类问题）。
  void reset() {
    scanMicros = 0;
    copyMicros = 0;
    verifyMicros = 0;
    verifyCalls = 0;
    cleanupMicros = 0;
    dbMicros = 0;
    // 106：条目级四段同理，跨轮残留会让下一轮看起来"多花了时间"。
    entryMatchMicros = 0;
    entryMatchCalls = 0;
    entryBytesMicros = 0;
    entryBytesCalls = 0;
    entryEntityMicros = 0;
    entryEntityCalls = 0;
    entryRenameMicros = 0;
    entryRenameCalls = 0;
  }

  void recordScan(Duration elapsed) => scanMicros += elapsed.inMicroseconds;

  void recordCopy(Duration elapsed) => copyMicros += elapsed.inMicroseconds;

  /// 一次校验的耗时**与调用次数**：只有耗时看不出"是慢了还是一次数多了"。
  void recordVerify(Duration elapsed) {
    verifyMicros += elapsed.inMicroseconds;
    verifyCalls++;
  }

  void recordCleanup(Duration elapsed) =>
      cleanupMicros += elapsed.inMicroseconds;

  void recordDb(Duration elapsed) => dbMicros += elapsed.inMicroseconds;

  /// 日志后缀，与「下载目录迁移结束」拼在同一行。
  ///
  /// 五项**始终全带**（哪怕 0）：缺项会让读者以为那一段没测，实际可能只是
  /// 本轮走了整目录快路径（copy/verify/cleanup 天然为 0）。
  String get suffix {
    final buffer = StringBuffer('；耗时')
      ..write(' scan=${_millis(scanMicros)}')
      ..write(' copy=${_millis(copyMicros)}')
      ..write(' verify=${_millis(verifyMicros)}')
      ..write('(n=$verifyCalls)')
      ..write(' cleanup=${_millis(cleanupMicros)}')
      ..write(' db=${_millis(dbMicros)}')
      ..write(entryProbeSuffix)
      // 111 单文件复制内部分项（仅 PICA_COPY_PROBE=1 时非空）
      ..write(copyIoProbe.suffix)
      // P13 文件级快路径分项（仅 PICA_FAST_PROBE=1 时非空）
      ..write(fastCopyProbe.suffix);
    return buffer.toString();
  }

  /// 106 · 条目级四段（**仅** `PICA_ENTRY_PROBE=1` 时输出）。
  ///
  /// 全部是 4 个 worker 的**累加和**，不可与 `copy` 墙钟相加/相减；
  /// `entity` 包含 `rename`（`rename` 只占其中最后的 rename 一步）。
  String get entryProbeSuffix {
    if (!kEntryProbeEnabled || entryEntityCalls == 0) return '';
    return ' entryProbe('
        'match=${_millis(entryMatchMicros)}/$entryMatchCalls '
        'bytes=${_millis(entryBytesMicros)}/$entryBytesCalls '
        'entity=${_millis(entryEntityMicros)}/$entryEntityCalls '
        'rename=${_millis(entryRenameMicros)}/$entryRenameCalls)';
  }

  static String _millis(int micros) => '${micros ~/ 1000}ms';
}

/// 生产探针实例：迁移内部写、controller 读来拼日志。
final DownloadMigrationTimingProbe downloadMigrationTimingProbe =
    DownloadMigrationTimingProbe();

/// 092 步骤 2 的测试 seam：把分段耗时清零。
///
/// 生产由 `DownloadMigrationController.start` 每轮开头调用（必须在 seed 之前，
/// 否则 seed 时间会上一轮残留），测试在 `setUp` 里调。
@visibleForTesting
void debugResetMigrationTimingProbe() => downloadMigrationTimingProbe.reset();

/// 单个 awaitable 的分段计时：`start()` 之后 `stop()` 一次并累加。
///
/// 只包一个函数调用，不与业务分支耦合 —— 任何调用点加/删都不需要改判定。
Future<T> _timedBy<T>(
  void Function(Duration) record,
  Future<T> Function() action,
) async {
  final watch = Stopwatch()..start();
  try {
    return await action();
  } finally {
    // 失败、异常同样计入：耗时归因不关心成功与否，而抛异常的那次往往最贵。
    record(watch.elapsed);
  }
}

/// 080 P1 的失败注入：返回非 null 时 `_moveEntity` 的 rename **必失败**。
///
/// 为什么需要它：真实文件系统上稳定造出 `EXDEV`/`EPERM`/`EACCES` 只能靠挂载点
/// 或权限，Windows 与 Linux 行为还不一样。注入了才能在任意平台断言"计数 +
/// `debugLastRenameFailure` + 回退语义不变"。
///
/// 生产代码永远不写它 —— 为 null 时行为与改动前完全一致。
@visibleForTesting
OSError? Function(String name)? debugMigrationRenameFails;

/// 081 P1 的失败注入：非 null 且返回非空时，对应步骤的**目录 rename 必失败**。
///
/// 参数是步骤标签：`'target_to_backup'`（§5.2-2）或 `'source_to_target'`
/// （§5.2-3）。真实文件系统上稳定造出这两个失败（尤其是第 3 步）需要挂载点/
/// 权限，注入了才能在任意平台断言「回滚 + 重开库 + 走逐条目」。
///
/// 生产代码永远不写它 —— 为 null 时行为与真实 `Directory.rename` 完全一致。
@visibleForTesting
String? Function(String step)? debugWholeRenameStepFails;

/// 081 复查 seam：在整目录窗口内的节点上等待（模拟窗口内别的入口调用 init）。
///
/// 生产永远为 null。当前只在 marker 落盘后、第 2 步之前触发 `'marker_written'`，
/// 让测试能在「活动库已关、目录已开始改名」的窗口中间调用自愈读点。
@visibleForTesting
Future<void> Function(String step)? debugWholeRenameStepPause;

/// 复核前的注入点：核心 `rename` **已经返回成功之后**、校验/切设置之前调用。
///
/// 存在的唯一理由是让测试能在真实文件系统上造出"rename 说成功、内容其实
/// 不对"的现场（误触 rename 的返回值正是本函数要防的事故形态）。生产永远
/// 为 null。
@visibleForTesting
Future<void> Function(String step)? debugWholeRenameAfterCoreRename;

/// 复制过程中的暂存后缀。
///
/// **这是防数据丢失的关键**：复制一个目录时先写到 `<名字><后缀>`，整份复制完了
/// 才改成正式名字。于是目标目录里只要出现正式名字，就一定是一份**完整副本**，
/// 后面"目标已存在 → 跳过并清理源"才是安全的。
///
/// 少了这层保护，一次中断留下的半成品目录会在下次迁移时被当成"已经搬好了"，
/// 进而把唯一的完整副本（旧目录里那份）删掉 —— 那就是真的丢数据。
const String kDownloadMigrationPartialSuffix = '.__picakeep_partial__';

/// 长名字条目用的**短 staging 前缀**（121）。
///
/// ## 为什么需要它（真机 bug）
///
/// 上面那个后缀是 21 个字节。FUSE/ext4 的**单个文件名上限是 255 字节**。
/// 实测失败样本（主力机 `/1/pica/test/测试集`）：
///
/// ```
/// 原名            240 字节 → mkdir OK
/// 加 .__picakeep_partial__  261 字节 → mkdir: File name too long
/// ```
///
/// 于是任何名字 > 234 字节的条目都**整个迁移失败**（`Creation failed`），
/// 而且这属于「跑一半失败」——用户看到的是「明明有内容却没搬过去」。
///
/// 修法：staging 名字超限时，改用同目录下的 `.pk_partial_<8位哈希>`。
/// 仍然在**同一个父目录**里，所以 `rename` 依旧是同卷原子操作。
const String kDownloadMigrationShortPartialPrefix = '.pk_partial_';

/// 124 · 测试开关：复制完成后**保留源目录**（跳过删源）。
///
/// `--dart-define=PICA_COPY_KEEP_SOURCE=1` 开启；默认关 ⇒ 生产行为逐字不变。
///
/// 用途：
/// - 反复测复制速度时，不必每轮把源重新播回来（源不会被删）；
/// - 与 MT / TwinTrack 在同一份数据上反复对比，状态可控；
/// - 排查「目标已存在且内容不匹配」这类续跑问题时，源始终完整。
///
/// 注意：开启后旧目录会**保留全部内容**（等于多一份副本），
/// 只适合测试，不要在生产默认上开。
const bool kCopyKeepSourceEnabled =
    String.fromEnvironment('PICA_COPY_KEEP_SOURCE', defaultValue: '') == '1';

/// 单测 seam：因 [kCopyKeepSourceEnabled] 而跳过的删源次数。
@visibleForTesting
int debugCopyKeepSourceSkippedDeletes = 0;

/// 该名字是否是本次迁移留下的 staging 残留（两种形态都要认）。
bool isMigrationPartialName(String name) =>
    name.endsWith(kDownloadMigrationPartialSuffix) ||
    name.startsWith(kDownloadMigrationShortPartialPrefix);

/// 32 位 FNV-1a，用于给超长条目名生成**稳定**的短 staging 名。
///
/// 必须稳定：崩溃后重跑要能找到并清掉上一次的残留，随机名会让它永远留着。
String _shortNameHash(String input) {
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode(input)) {
    hash ^= byte;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

/// 计算某个目标路径对应的 staging 路径。
///
/// 默认 `目标名 + kDownloadMigrationPartialSuffix`；若拼出来的**单段名字**
/// 超过 255 字节，改用同目录短名，避免 `File name too long`。
String stagingPathFor(String destinationPath) {
  final candidate = '$destinationPath$kDownloadMigrationPartialSuffix';
  if (utf8.encode(p.basename(candidate)).length <= 255) {
    return candidate;
  }
  return p.join(
    p.dirname(destinationPath),
    '$kDownloadMigrationShortPartialPrefix${_shortNameHash(p.basename(destinationPath))}',
  );
}

/// 条目级并发的测试注入点（074 §4 P1-3）。
///
/// `0` = 按条目数自适应；>0 = 强制该并发数（测试用来复现"多条在飞"）。
/// 生产代码不写它 —— 这是**内部常量**，不加设置项。
@visibleForTesting
int debugMigrationConcurrencyOverride = 0;

@visibleForTesting
Duration debugMigrationCleanupProgressInterval =
    const Duration(milliseconds: 50);

/// 测试注入：强制关闭文件级快路径，回到条目级路径。
///
/// 生产默认 `true`。少数既有 A/B / 适配器主链用例测的是条目级分块复制，
/// 必须显式关闭本快路径；快路径本身由 `migration_fast_copy_test.dart`
/// 与真机小数据集覆盖。
@visibleForTesting
bool debugFastCopyEnabled = true;

/// 测试注入：即使入口预扫已经把清单准备好，也**不**交给快路径复用。
///
/// 只用来做等价性 A/B 的"旧行为"那一臂：同一份源目录分别走「复用预扫」与
/// 「快路径自扫」，断言两者产出的目标树 / 统计逐项相同。生产恒为 `false`，
/// 且它不改变任何构建期配置（不是开关，是单测的对照臂）。
@visibleForTesting
bool debugFastCopyIgnoreKnownTree = false;

/// 条目级并发的合法下界（093 并发标定）。
const int kMigrationConcurrencyMin = 1;

/// 条目级并发的合法上界（093 并发标定）。
///
/// 上界刻意压到 8：条目级 worker 共享一个 isolate，文件复制是"读一块 + 写
/// 一块"的同步内核调用，再多的 worker 也只会把页缓存和 FAT/sdcardfs 的元数据
/// 锁抢得更碎。8 是"还能解释清楚"的上限，不是性能拐点。
const int kMigrationConcurrencyMax = 8;

/// 构建期 seam：`--dart-define=PICA_MIGRATION_CONCURRENCY=<n>`（093）。
///
/// 与 `file_copy_progress.dart` 的 `PICA_COPY_CHUNK_BYTES` 同一写法：一次构建
/// 只动这一个值，profile 包里也能切换条目级并发。**默认空串 ⇒ 未覆盖**，
/// 于是 [_migrationConcurrency] 的行为与改动前逐字一致（Android 仍恒 1）。
///
/// 为什么用字符串而不是 `int.fromEnvironment`：非法值（`abc` / `99`）必须能被
/// 识别并**回落默认**，而 `int.fromEnvironment` 对非数字只会给 0、对 99 则
/// 原样放行，两者都不符合"只接受 1..8"。
const String _kMigrationConcurrencyBuildDefine =
    String.fromEnvironment('PICA_MIGRATION_CONCURRENCY', defaultValue: '');

/// 解析构建期 define：只接受 `1..8`，其余一律返回 `0`（= 未覆盖）。
///
/// - `null` / 空串 / 纯空白 ⇒ 0（常规构建）；
/// - 非纯十进制数字（`abc`、`2x`、`1.5`、`0x4`）⇒ 0；
///   **必须自己判**：Dart 的 `int.tryParse('0x4')` 会返回 4（接受十六进制前缀），
///   直接用它会让一个明显写错的档位变成有效实验值；
/// - `0` / 负数 ⇒ 0（"关闭覆盖"，不是"零并发"）；
/// - `> 8` ⇒ 0（**不 clamp**：`99` 是笔误，悄悄改成 8 会让一次输错的实验
///   被记成有效档位，数据就不可信了；回落到已知安全的默认路径更诚实）。
@visibleForTesting
int debugParseMigrationConcurrencyDefine(String? raw) {
  final text = (raw ?? '').trim();
  if (text.isEmpty) {
    return 0;
  }
  if (!RegExp(r'^[0-9]+$').hasMatch(text)) {
    return 0;
  }
  final value = int.tryParse(text);
  if (value == null) {
    return 0;
  }
  if (value < kMigrationConcurrencyMin || value > kMigrationConcurrencyMax) {
    return 0;
  }
  return value;
}

/// 本次构建生效的并发覆盖；`0` = 未覆盖（走自适应 / 平台默认）。
int effectiveMigrationConcurrencyOverride() =>
    debugParseMigrationConcurrencyDefine(_kMigrationConcurrencyBuildDefine);

/// 并发解析的**唯一**入口：单测覆盖 > 构建期覆盖 > 平台/条目数自适应。
///
/// 抽成纯函数（平台与两个覆盖都当参数）是为了让"Android 未覆盖恒 1"和
/// "单测覆盖优先于构建期覆盖"能在任何宿主上被真实断言 —— 否则 Windows 测试机
/// 只能写 `if (Platform.isAndroid)` 的空分支，等于没测。
///
/// 两个覆盖都限制在 [kMigrationConcurrencyMin]..[kMigrationConcurrencyMax]：
/// 单测 seam 写超范围时 clamp（测试要的是"复数条在飞"，不是某个精确值），
/// 构建期 define 写超范围时由 [effectiveMigrationConcurrencyOverride] 直接
/// 回落 0。两条语义不同是刻意的：一个是内存里的测试开关，一个是打包进去的
/// 实验档位。
@visibleForTesting
int resolveMigrationConcurrency({
  required int entries,
  required bool isAndroid,
  required int debugOverride,
  required int buildOverride,
}) {
  if (debugOverride > 0) {
    return debugOverride.clamp(
      kMigrationConcurrencyMin,
      kMigrationConcurrencyMax,
    );
  }
  if (buildOverride > 0) {
    return buildOverride.clamp(
      kMigrationConcurrencyMin,
      kMigrationConcurrencyMax,
    );
  }
  if (isAndroid) {
    return 4;
  }
  if (entries < 50) {
    return 1;
  }
  if (entries <= 500) {
    return 2;
  }
  return 4;
}

/// 迁移条目级并发数（074 §4 P1-3 + 093 并发标定）。
///
/// - 单测覆盖（`> 0`）优先；
/// - 其次 `--dart-define=PICA_MIGRATION_CONCURRENCY`（只在 1..8 时生效）；
/// - 都没有时 Android 用 4，桌面 `< 50` 用 1、`50–500` 用 2、`> 500` 用 4。
int _migrationConcurrency(int entries) => resolveMigrationConcurrency(
      entries: entries,
      isAndroid: Platform.isAndroid,
      debugOverride: debugMigrationConcurrencyOverride,
      buildOverride: effectiveMigrationConcurrencyOverride(),
    );

/// 实验覆盖的日志后缀：**只有构建期 define 命中 1..8 时才非空**。
///
/// 未传 define 时返回空串 ⇒「下载目录迁移结束」整行逐字不变（生产零影响）。
/// 位在耗时之后、失败项之前：那一行才是每轮 A/B 摘取的整行。
@visibleForTesting
String formatMigrationConcurrencyExperimentSuffix(int effectiveOverride) =>
    effectiveOverride > 0 ? ' conc=$effectiveOverride（实验覆盖）' : '';

/// 本次构建的实验覆盖日志后缀（未覆盖 = 空串）。
String get migrationConcurrencyExperimentSuffix =>
    formatMigrationConcurrencyExperimentSuffix(
      effectiveMigrationConcurrencyOverride(),
    );

/// 测试用：暴露自适应并发数（生产代码不要读它）。
@visibleForTesting
int debugMigrationConcurrencyFor(int entries) => _migrationConcurrency(entries);

/// 测试用：显式指定平台后的并发数（生产代码不要读它）。
@visibleForTesting
int debugMigrationConcurrencyForPlatform(
  int entries, {
  required bool isAndroid,
}) =>
    resolveMigrationConcurrency(
      entries: entries,
      isAndroid: isAndroid,
      debugOverride: debugMigrationConcurrencyOverride,
      buildOverride: effectiveMigrationConcurrencyOverride(),
    );

// ---------------------------------------------------------------------------
// 098 · 进度回调开销归因：`--dart-define=PICA_MIGRATION_SILENT_PROGRESS=1`
//
// 097 §5 的第一嫌疑：迁移按「≥1 MiB 或 ≥100 ms」报进度，097 估计 632 MB 约
// 600+ 次；098 按真实文件尺寸重算，节流是**每文件重置**的，字节级回调下界只有
// 161 次（126 个文件 ≥1 MiB）+ 53 条目完成 + 53 清理 ≈ 267 次。实测 A/B 六轮
// 区间不重叠：copy 中位 6,720 → 4,778 ms（−1,942 ms）。
//
// 这条链是：`onProgress` → `DownloadMigrationController.notifyListeners()` →
// 任务壳 `_onDownloadMigrationChanged` 再 notify → 进度弹窗 `AnimatedBuilder`
// 重建；097 的裸复制 bench 里 `onProgress == null`，完全不含这块。
//
// ## 为什么不是把 `onProgress` 一路传成 null
//
// `_copyThenCleanUp` / `_moveEntryByEntry` 里 `onBytes` 的**有无同时决定复制
// 实现**：`onBytes == null` 时 `_copyEntity` 走 `File.copy`（内核 sendfile，
// 097 g4 实测 1,030 ms），非 null 时走 64 KiB 分块（097 g1 实测 2,743 ms）。
// 若把 onProgress 置 null 再逐层传下去，B 组会同时换掉复制实现，测出来的是
// 「sendfile + 无进度」的合成收益，无法归因到进度回调本身。
//
// 所以本开关**只切断最外层回调**：字节进度管线、1 MiB/100 ms 节流判定、
// 分块复制路径全部保留，只把回调体变成空实现（不构造 DownloadMigrationProgress、
// 不 notifyListeners、不触发任何 rebuild）。
// ---------------------------------------------------------------------------

/// 098 构建期开关：`1` = 迁移内部不再向外发 [DownloadMigrationProgress]。
///
/// 只接受 `'1'`（`'0'` / 未传 / 其它任何值 ⇒ 关闭），与 094 的
/// `parseCopyHotPathSwitch` 同一口径：写错的 define 绝不悄悄变成有效档位。
const String _kMigrationSilentProgressBuildDefine =
    String.fromEnvironment('PICA_MIGRATION_SILENT_PROGRESS', defaultValue: '');

/// 单测 seam：`>= 0` 时覆盖开关（0/1）；`-1` 表示用构建期 define。
@visibleForTesting
int debugMigrationSilentProgressOverride = -1;

/// 本次构建是否静默迁移进度（0/1）：单测覆盖 > 构建期 define > 默认 0。
int effectiveMigrationSilentProgress() {
  if (debugMigrationSilentProgressOverride >= 0) {
    return debugMigrationSilentProgressOverride;
  }
  return parseCopyHotPathSwitch(_kMigrationSilentProgressBuildDefine, 0);
}

/// 「下载目录迁移结束」行的实验后缀：**仅**开关命中 1 时非空（前导一个空格）。
///
/// 默认构建返回空串 ⇒ 该行逐字不变。存在的理由：A/B 两组 APK 只有
/// `libapp.so` 不同，日志必须自己说出这一轮装的是哪一组，否则无法归因。
String get migrationSilentProgressExperimentSuffix =>
    effectiveMigrationSilentProgress() == 1 ? ' silentProgress=1' : '';

/// 迁移前的空间预检结果（082 P0）。
///
/// 语义**不是**"空间不够就拒绝迁移"，而是"空间不够就禁止 copy 回退"：
/// rename 不需要空间，空间只影响「rename 失败后复制」这条回退路径。
class DownloadMigrationSpaceCheck {
  const DownloadMigrationSpaceCheck({
    required this.allowCopyFallback,
    required this.requiredBytes,
    required this.availableBytes,
    required this.reason,
  });

  /// `false` = rename 失败时**宁可报错保源，也不复制**。
  final bool allowCopyFallback;

  /// 本次迁移真实要搬的字节数（已按 `directory` 去重、已排除递归文件数为 0
  /// 的空壳，并已计入 1.05 系数与 256 MiB 余量）；`-1` = 无法确定。
  final int requiredBytes;

  /// 目标卷可用字节（`df -k` 的 `Available` × 1024）；`-1` = 未知。
  final int availableBytes;

  /// `'ok'` / `'insufficient_for_fallback'` / `'unknown'`。
  ///
  /// `'unknown'` 与 `'insufficient_for_fallback'` 都禁止 copy 回退。
  final String reason;

  String _mib(int bytes) =>
      bytes < 0 ? '未知' : (bytes / 1024 / 1024).toStringAsFixed(1);

  /// 日志安全的一行：只有数字，没有作品名/完整路径（080 R6 口径）。
  String get toLogLine => '需要 ${_mib(requiredBytes)} MiB；'
      '可用 ${_mib(availableBytes)} MiB；'
      'copyFallback=${allowCopyFallback ? 'allowed' : 'blocked'}（$reason）';
}

/// copy 模式**开始复制之前**的空间预检结论。
///
/// 与 [DownloadMigrationSpaceCheck] 判的是**两个不同问题**：
/// - 那条问"rename 失败后还要不要回退复制"（move 模式；rename 本身不吃空间）；
/// - 这条问"现在立刻整份复制，会不会中途 ENOSPC"。
///
/// 为什么 copy 模式必须单独有一条：copy 的峰值占用是**双份**（源不删 + 目标
/// 写满）。目标卷放不下整份副本时，中途 ENOSPC 会留下"旧目录还在、新目录
/// 一半"的现场 —— 比一开始就拒绝糟糕得多（现场口径：待搬 16 GB / 只剩 2.8 GB）。
class DownloadCopySpaceCheck {
  const DownloadCopySpaceCheck({
    required this.allowed,
    required this.requiredBytes,
    required this.availableBytes,
    required this.reason,
    this.rescannedSource = false,
  });

  /// `false` = **一个文件都不要开始复制**。
  final bool allowed;

  /// 这次复制要写入目标卷的字节数（已含 [debugMigrationSpaceFactor]）；`-1` = 未知。
  final int requiredBytes;

  /// 目标卷可用字节（`df -k` 的 `Available` × 1024）；`-1` = 未知。
  final int availableBytes;

  /// `'ok'` / `'insufficient'` / `'unknown'` / `'not_applicable'`（桌面无 `df`）。
  final String reason;

  /// `true` = 入口预扫未知（超预算 / 条目读失败），本闸门**自己重扫了一遍源树**
  /// 才拿到 [requiredBytes]。
  ///
  /// 两种口径都是**真实字节**（不是库 `size` 估算），但这个标志必须留在结果里：
  /// ①日志里要能看出这一轮多付了一趟遍历；②预检与复制用的是两次独立扫描，
  /// 排查"预检说够、复制却 ENOSPC"时要先看这里。
  final bool rescannedSource;

  String _mib(int bytes) =>
      bytes < 0 ? '未知' : (bytes / 1024 / 1024).toStringAsFixed(1);

  /// 日志安全的一行：只有数字，没有作品名/完整路径（080 R6 口径）。
  String get toLogLine => '需要 ${_mib(requiredBytes)} MiB；'
      '可用 ${_mib(availableBytes)} MiB；'
      '允许复制=${allowed ? 'yes' : 'no'}（$reason'
      '${rescannedSource ? '；预扫未知，已重扫源树' : ''}）';

  /// 拒绝时给用户看的一句话：**必须同时说清"要多少"和"剩多少"**，并给出两条
  /// 可执行的出路 —— 只报"空间不足"而不给数字，用户无从判断该清多少。
  ///
  /// 文案只说"没有复制任何文件"，不说"目标保持原样"（MF-1 复查）：生产链路上
  /// 写目标之前那次预检（`DownloadMigrationController.start`）拒绝时目标确实
  /// 一个条目都没有；但引擎内那道闸是**第二次**判定，若两次之间可用空间变少
  /// （别的进程写入 / 用户新下载），拒绝时目标里可能已经有 seed 出来的
  /// `download.db` 与 `.nomedia` —— 那两样是迁移自己的控制文件，不是内容副本。
  String get errorMessage => reason == 'insufficient'
      ? '空间不足：这次迁移要复制 ${_mib(requiredBytes)} MiB，'
          '目标位置只剩 ${_mib(availableBytes)} MiB 可用。'
          '为避免只搬一半，本次迁移没有开始，没有复制任何文件。'
          '请清理空间后重试，或改用「存储紧张模式」（同盘目录改名不占额外空间）。'
      : '无法确认目标位置的可用空间：这次要复制 ${_mib(requiredBytes)} MiB。'
          '为避免只搬一半，本次迁移没有开始，没有复制任何文件。'
          '请换到系统能读到空间信息的位置后重试，或改用「存储紧张模式」。';

  /// 通知栏一行的短结论（MF-3）：**绝不能说"完成"**。
  ///
  /// 与 [errorMessage] 的分工：那个是对话框正文（多句、给两条出路），
  /// 这个是锁屏/通知栏里的一行，必须一眼看出"没搬成、因为空间"。
  String get abortNotice => reason == 'insufficient'
      ? '空间不足已中止：需要 ${_mib(requiredBytes)} MiB，'
          '目标只剩 ${_mib(availableBytes)} MiB'
      : '无法确认目标可用空间，已中止：需要 ${_mib(requiredBytes)} MiB';
}

/// 最近一次 [checkCopyMigrationSpace] 的结果（测试断言 + 诊断用）。
///
/// 刻意与 [debugLastSpaceCheck] 分开：copy 模式"没有回退复制"是既有契约
/// （`download_migration_copy_safety_test.dart` 断言 copy 模式不写它）。
@visibleForTesting
DownloadCopySpaceCheck? debugLastCopySpaceCheck;

/// 082 可调项：`required` 的安全系数（默认 1.05）。
@visibleForTesting
double debugMigrationSpaceFactor = 1.05;

/// 082 可调项：`required` 的固定余量（默认 256 MiB）。
@visibleForTesting
int debugMigrationSpaceMarginBytes = 256 * 1024 * 1024;

/// 082 空间探针 seam：返回目标卷可用字节，`-1` = 未知。
///
/// 单测**必须**注入它：真实 `df` 在 Windows 测试机上不存在，在生产机上也可能
/// 被 SELinux 拒绝（082 R1）。
@visibleForTesting
Future<int> Function(String probePath)? debugMigrationSpaceProbe;

/// 最近一次 [checkDownloadMigrationSpace] 的结果（测试断言 + 诊断用）。
@visibleForTesting
DownloadMigrationSpaceCheck? debugLastSpaceCheck;

/// 082 P0 的纯函数：解析 `df -k` 输出里的 `Available`（KiB）。
///
/// 实测 Android 输出 6 列（`Filesystem 1K-blocks Used Available Use% Mounted`），
/// `parts[3]` 是 Available；不足 4 列或不是非负整数 ⇒ `-1`（未知）。
@visibleForTesting
int debugParseDfAvailableBytes(String output) => _parseDfAvailableBytes(output);

/// 082 P0：算出"真实要搬多少"并探测目标卷可用空间。
///
/// - `requiredBytes`：读 `from/download.db`，按 `directory` 去重（同目录取 max），
///   再对每个目录**递归**数文件；递归文件数 == 0 的目录按 **0** 计（空壳排除）。
///   读不到 db 时退化为递归统计 `from` 的真实字节。
/// - `availableBytes`：对 `to` 或它最近存在的祖先跑 `df -k`。
/// - 拿不到空间（`-1`）⇒ `allowCopyFallback = false`（宁可不回退，也不静默丢）。
///
/// ⚠️ 桌面（Windows 测试机 / 桌面构建）没有 `df`，也没有真机上那种跨卷静默复制
/// 的现场；此时**不注入探针**就保持既有语义（允许回退），否则 080 的既有
/// EXDEV 回退用例会全部变成"禁止回退"。Android 一律强制预检。
Future<DownloadMigrationSpaceCheck> checkDownloadMigrationSpace({
  required String from,
  required String to,
}) async {
  final sourcePath = _normalize(from);
  final targetPath = _normalize(to);
  DownloadMigrationSpaceCheck remember(DownloadMigrationSpaceCheck check) {
    debugLastSpaceCheck = check;
    return check;
  }

  if (sourcePath.isEmpty) {
    return remember(const DownloadMigrationSpaceCheck(
      allowCopyFallback: false,
      requiredBytes: -1,
      availableBytes: -1,
      reason: 'unknown',
    ));
  }
  // 源目录不存在 = 本来就没有活要干：预检不该制造一条"空间不足"的噪音。
  try {
    if (!await Directory(sourcePath).exists()) {
      return remember(const DownloadMigrationSpaceCheck(
        allowCopyFallback: true,
        requiredBytes: 0,
        availableBytes: -1,
        reason: 'ok',
      ));
    }
  } catch (_) {
    // 探测失败按"未知"处理，不能当空。
    return remember(const DownloadMigrationSpaceCheck(
      allowCopyFallback: false,
      requiredBytes: -1,
      availableBytes: -1,
      reason: 'unknown',
    ));
  }

  // 桌面（Windows 测试机 / 桌面构建）没有 `df`，也没有真机上那种跨卷静默复制
  // 的现场；此时**不注入探针**就保持既有语义（允许回退），也不做那次昂贵的
  // 递归预扫。Android 一律强制预检。
  if (!Platform.isAndroid && debugMigrationSpaceProbe == null) {
    return remember(const DownloadMigrationSpaceCheck(
      allowCopyFallback: true,
      requiredBytes: -1,
      availableBytes: -1,
      reason: 'ok',
    ));
  }

  // 目标在源内部时（真机实证配置）排除目标子树：那部分内容已经在目标卷上，
  // 不该被算成"还要再写一份"。
  final requiredBytes =
      await _requiredMigrationBytes(sourcePath, excludeSubtree: targetPath);
  if (requiredBytes < 0) {
    return remember(const DownloadMigrationSpaceCheck(
      allowCopyFallback: false,
      requiredBytes: -1,
      availableBytes: -1,
      reason: 'unknown',
    ));
  }

  final probePath = await _nearestExistingPath(targetPath);
  var availableBytes = -1;
  if (probePath != null) {
    try {
      availableBytes = await (debugMigrationSpaceProbe ??
          _defaultMigrationSpaceProbe)(probePath);
    } catch (_) {
      availableBytes = -1;
    }
  }
  if (availableBytes < 0) {
    return remember(DownloadMigrationSpaceCheck(
      allowCopyFallback: false,
      requiredBytes: requiredBytes,
      availableBytes: -1,
      reason: 'unknown',
    ));
  }
  final allow = availableBytes >= requiredBytes;
  return remember(DownloadMigrationSpaceCheck(
    allowCopyFallback: allow,
    requiredBytes: requiredBytes,
    availableBytes: availableBytes,
    reason: allow ? 'ok' : 'insufficient_for_fallback',
  ));
}

/// copy 模式的空间预检：**开始复制之前**确认目标卷放得下整整一份副本。
///
/// 这是**唯一**一处 copy 空间判定，三个入口都调它：
/// 引擎的 copy 分支（[migrateDownloadEntries]）、controller 的迁移入口
/// （`DownloadMigrationController.start`，在 seed/.nomedia 之前）、
/// 「复制到本应用」（[copyDirectoryContents]）。
///
/// - [scannedBytes] 是入口预扫已经算过的**真实 stat 字节和**
///   （`DownloadMigrationScanPlan.totalBytes`）。直接复用，**不再遍历第二遍** ——
///   真机上"遍历 + 每文件 stat"一趟约 10 s，为一次预检再付一遍不值得。
/// - 传 `null` 表示预扫未知（超 8 s 预算 / 某条目读失败）：本函数**自己只读地
///   重扫一遍源树**（[_measureSourceBytesForCopy]），拿到同一口径的真实字节。
///   这趟扫描该付就付 —— 它只在预算被打断时发生，而"少估 ⇒ 中途 ENOSPC"
///   的代价比多花几秒高一个数量级。
/// - **绝不退回库 `size` 估算**（MF-2）：`_readDownloadDirectorySizes` 在空表上
///   返回 `{}` 时，旧口径的 `required` 恒等于一个与磁盘内容无关的常数，而且
///   根级文件与库外的孤儿目录一个字节都不计 —— 方向是**估少**，会放过
///   "放不下"的迁移。量不出真实字节（IO/权限）⇒ 直接拒绝
///   （`reason == 'unknown'`），不猜。
/// - 安全余量用本文件既有的 [debugMigrationSpaceFactor]（1.05）。**不叠加**
///   [debugMigrationSpaceMarginBytes]：那 256 MiB 是给"库 `size` 列 MiB 估算"
///   兜底的粗余量，而这里的前提是**真实字节**；叠加会把"5 MiB 源 → 10 MiB
///   可用"这种完全放得下的迁移误拦。
/// - 桌面（无 `df`、未注入探针）与 [checkDownloadMigrationSpace] 同一条闸门：
///   不做这次预检，保持既有语义（桌面构建没有真机上那种跨卷现场）。
/// - 探不到空间 ⇒ **拒绝**：copy 模式的失败代价是半个现场，与 082
///   「拿不到空间就不冒险」同一条口径。
Future<DownloadCopySpaceCheck> checkCopyMigrationSpace({
  required String from,
  required String to,
  required int? scannedBytes,
}) async {
  DownloadCopySpaceCheck remember(DownloadCopySpaceCheck check) {
    debugLastCopySpaceCheck = check;
    return check;
  }

  if (!Platform.isAndroid && debugMigrationSpaceProbe == null) {
    return remember(const DownloadCopySpaceCheck(
      allowed: true,
      requiredBytes: -1,
      availableBytes: -1,
      reason: 'not_applicable',
    ));
  }
  final sourcePath = _normalize(from);
  final targetPath = _normalize(to);
  // 源不存在 = 本来就没有活要干：预检不该制造一条"空间不足"的噪音。
  try {
    if (!await Directory(sourcePath).exists()) {
      return remember(const DownloadCopySpaceCheck(
        allowed: true,
        requiredBytes: 0,
        availableBytes: -1,
        reason: 'ok',
      ));
    }
  } catch (_) {
    return remember(const DownloadCopySpaceCheck(
      allowed: false,
      requiredBytes: -1,
      availableBytes: -1,
      reason: 'unknown',
    ));
  }

  var rescannedSource = false;
  var bytes = scannedBytes;
  if (bytes == null) {
    // 预扫未知：自己量（只读）。量不出来 ⇒ 拒绝，不拿库 size 冒充。
    rescannedSource = true;
    final measure =
        await _measureSourceBytesForCopy(from: sourcePath, to: targetPath);
    if (measure == null) {
      LogManager.addLog(
        LogLevel.error,
        'DownloadMigration',
        '迁移前空间预检：预扫未知，重扫源树也读不出字节 ⇒ 拒绝'
            '（fromRoot=${_logRootLabel(sourcePath)}）',
      );
      return remember(const DownloadCopySpaceCheck(
        allowed: false,
        requiredBytes: -1,
        availableBytes: -1,
        reason: 'unknown',
        rescannedSource: true,
      ));
    }
    if (measure.hadLinks) {
      // 链接不会被复制（`_copyDirectory` / 快路径对链接一律抛错），所以它的
      // 字节本来就不会写到目标卷；这里只留证据，不把整轮迁移判死。
      LogManager.addLog(
        LogLevel.warning,
        'DownloadMigration',
        '迁移前空间预检：源树里有链接，已按可复制文件计字节'
            '（fromRoot=${_logRootLabel(sourcePath)}）',
      );
    }
    bytes = measure.bytes;
  }
  // 源里一个字节都没有：没有东西要写，不该报"空间不足"。
  if (bytes == 0) {
    return remember(DownloadCopySpaceCheck(
      allowed: true,
      requiredBytes: 0,
      availableBytes: -1,
      reason: 'ok',
      rescannedSource: rescannedSource,
    ));
  }

  final requiredBytes = (bytes * debugMigrationSpaceFactor).ceil();

  final probePath = await _nearestExistingPath(targetPath);
  var availableBytes = -1;
  if (probePath != null) {
    try {
      availableBytes = await (debugMigrationSpaceProbe ??
          _defaultMigrationSpaceProbe)(probePath);
    } catch (_) {
      availableBytes = -1;
    }
  }
  if (availableBytes < 0) {
    return remember(DownloadCopySpaceCheck(
      allowed: false,
      requiredBytes: requiredBytes,
      availableBytes: -1,
      reason: 'unknown',
      rescannedSource: rescannedSource,
    ));
  }
  final allowed = availableBytes >= requiredBytes;
  return remember(DownloadCopySpaceCheck(
    allowed: allowed,
    requiredBytes: requiredBytes,
    availableBytes: availableBytes,
    reason: allowed ? 'ok' : 'insufficient',
    rescannedSource: rescannedSource,
  ));
}

/// `required`（含系数与余量）；`-1` = 无法确定。
///
/// 只服务 move 模式的「rename 失败后要不要回退复制」（[checkDownloadMigrationSpace]）。
/// copy 模式不走这里：它的结论必须来自真实字节（[checkCopyMigrationSpace]）。
///
/// ## 口径（MF-2）
///
/// **真实递归字节是下界，库 `size` 只能把它抬高、不能压低。**
///
/// 旧实现只统计 `download.db.directory` 里出现过的目录，且空表时返回
/// `0 × 1.05 + 256 MiB`（与磁盘内容完全无关）；根级文件（`history.db` /
/// `local_favorite.db` 确实是待搬条目）与库外的孤儿目录一个字节都不计。
/// 方向是**估少** ⇒ 放行 ⇒ 中途 ENOSPC ⇒「旧目录完整、新目录一半」，
/// 正是这道闸存在的唯一理由。现在：
///
/// - 先用 [_measureSourceBytesForCopy] 量真实字节（含根级文件、孤儿目录）；
/// - 库 `size` 只对**磁盘上确实有文件**的目录采信（空壳 / 幽灵目录按 0，
///   082 的既有契约），且取 `max(库值, 真实值)`；
/// - 量不出真实字节 ⇒ `-1`（未知），调用方按"不许回退"处理。
Future<int> _requiredMigrationBytes(
  String sourcePath, {
  String? excludeSubtree,
}) async {
  final measure = await _measureSourceBytesForCopy(
    from: sourcePath,
    to: excludeSubtree ?? '',
  );
  if (measure == null) return -1;
  var total = measure.bytes;
  final dbFile = File(p.join(sourcePath, kDownloadDatabaseFileName));
  var dbExists = false;
  try {
    dbExists = await dbFile.exists();
  } catch (_) {
    dbExists = false;
  }
  if (dbExists) {
    final directorySizes = await _readDownloadDirectorySizes(dbFile.path);
    if (directorySizes != null) {
      final realByDirectory = _bytesByLibraryDirectory(
        measure.sizes,
        directorySizes.keys,
      );
      var libraryBytes = 0;
      for (final item in directorySizes.entries) {
        final directory = _normalizeLibraryDirectory(item.key);
        final realBytes = realByDirectory[directory] ?? 0;
        // 空壳 / 库里指向的目录在磁盘上不存在：库值不可信，按 0 计。
        if (realBytes == 0) continue;
        // `size` 列单位是 MiB（实测；`download.dart:1025` 同口径）。
        final library = (item.value * 1024 * 1024).round();
        libraryBytes += library > realBytes ? library : realBytes;
      }
      if (libraryBytes > total) total = libraryBytes;
    }
  }
  return (total * debugMigrationSpaceFactor).ceil() +
      debugMigrationSpaceMarginBytes;
}

/// 库 `directory` 列的归一化（分隔符统一成 `/`、去掉首尾 `/`）。
String _normalizeLibraryDirectory(String directory) {
  var value = directory.trim().replaceAll('\\', '/');
  while (value.startsWith('/')) {
    value = value.substring(1);
  }
  while (value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

/// 把 `相对路径 -> 字节` 按**库里有记录的目录**归并求和。
///
/// 逐文件沿祖先链上溯（深度通常 ≤ 3），只记录 `wanted` 里出现的目录：
/// 比"每个目录扫一遍全表"少一个数量级，也不需要拿库里的字符串去拼路径
/// （`directory` 可能是 `../` 这类越界值）。
Map<String, int> _bytesByLibraryDirectory(
  Map<String, int> sizes,
  Iterable<String> wanted,
) {
  final targets = <String>{};
  for (final directory in wanted) {
    final normalized = _normalizeLibraryDirectory(directory);
    if (normalized.isNotEmpty) targets.add(normalized);
  }
  final result = <String, int>{};
  if (targets.isEmpty) return result;
  for (final entry in sizes.entries) {
    final current = entry.key.replaceAll('\\', '/');
    var parent = _parentDirectory(current);
    while (parent.isNotEmpty) {
      if (targets.contains(parent)) {
        result[parent] = (result[parent] ?? 0) + entry.value;
      }
      final next = _parentDirectory(parent);
      if (next == parent) break;
      parent = next;
    }
  }
  return result;
}

/// `a/b/c` → `a/b`；`a` → `''`（已到源根）。
String _parentDirectory(String path) {
  final index = path.lastIndexOf('/');
  if (index <= 0) return '';
  return path.substring(0, index);
}

/// 一份源树的只读字节测量结果。
typedef _SourceBytes = ({int bytes, Map<String, int> sizes, bool hadLinks});

/// 只读地量"这次要复制多少字节"。
///
/// 口径**逐条对齐** [migrateDownloadEntries] 的入口过滤（否则预检与真正复制的
/// 写入量会对不上）：
/// - 顶层 `download.db` / `download.db.bak-*` / `.nomedia` 不计（copy 不搬它们）；
/// - [to] 在 [from] 内部时，跳过通往目标的那条子树 —— 否则续跑会把已经在目标
///   里的副本再算一遍，直接把自己判成"放不下"；
/// - 链接**不计数**：`_copyDirectory` / 快路径对链接一律抛错，链接目标的字节
///   永远不会写到目标卷。`hadLinks` 交给调用方写一条警告。
///
/// 读不动（IO / 权限）⇒ `null`：字节数**未知**，调用方必须拒绝而不是猜。
Future<_SourceBytes?> _measureSourceBytesForCopy({
  required String from,
  required String to,
}) {
  if (debugMigrationFileSizeProbe != null) {
    return _measureSourceBytesForCopyHere(from: from, to: to);
  }
  return runMigrationIo(
      () => _measureSourceBytesForCopyHere(from: from, to: to));
}

Future<_SourceBytes?> _measureSourceBytesForCopyHere({
  required String from,
  required String to,
}) async {
  // 必须用 [_normalize]（统一成 `/`），不能用 `p.normalize`：Windows 上后者
  // 返回反斜杠，而 [_isInside] 是按 `'$parent/'` 前缀判的 —— 混用会让
  // "目标在源内部"判不出来，目标子树就被重复计入（真机配置直接误拦）。
  final root = _normalize(from);
  if (root.isEmpty) return null;
  final targetPath = _normalize(to);
  var excluded = '';
  if (targetPath.isNotEmpty &&
      targetPath != root &&
      _isInside(targetPath, root)) {
    excluded = p.relative(targetPath, from: root);
  }
  final sizes = <String, int>{};
  var bytes = 0;
  var hadLinks = false;
  try {
    await for (final entity
        in Directory(root).list(recursive: true, followLinks: false)) {
      final relative = p.relative(entity.path, from: root);
      if (excluded.isNotEmpty &&
          (relative == excluded || p.isWithin(excluded, relative))) {
        continue;
      }
      if (entity is Link) {
        hadLinks = true;
        continue;
      }
      if (entity is! File) continue;
      if (p.dirname(relative) == '.') {
        final name = p.basename(relative);
        if (name == kDownloadDatabaseFileName ||
            _isDownloadDatabaseBackupName(name) ||
            name == kNoMediaFileName) {
          continue;
        }
      }
      final size = _statFileSize(entity);
      sizes[relative] = size;
      bytes += size;
    }
  } catch (_) {
    return null;
  }
  return (bytes: bytes, sizes: sizes, hadLinks: hadLinks);
}

/// 读 `download.db` 的 `directory`/`size`；按 `directory` 去重（同目录取 max）。
///
/// **只读打开**：避免为一次预检产生 WAL/shm 副作用。读不到返回 `null`
/// （调用方退化为递归扫描），不抛。
///
/// ⚠️ **空表也返回 `null`**（MF-2）：`{}` 会被调用方当成"有估算、合计 0"，
/// 于是 `required` 退化成一个与磁盘内容无关的常数（旧口径是 256 MiB 整）。
/// "没有可用的行"与"读不出来"对**空间判定**是同一件事：都不许当 0 用。
Future<Map<String, double>?> _readDownloadDirectorySizes(String dbPath) =>
    runMigrationIo(() => _readDownloadDirectorySizesHere(dbPath));

Map<String, double>? _readDownloadDirectorySizesHere(String dbPath) {
  Database? db;
  try {
    db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    final rows = db.select('select directory, size from download;');
    final result = <String, double>{};
    for (final row in rows) {
      final directory = (row['directory'] as String? ?? '').trim();
      if (directory.isEmpty) continue;
      final raw = row['size'];
      final size = raw is num ? raw.toDouble() : 0.0;
      final previous = result[directory];
      if (previous == null || size > previous) {
        result[directory] = size;
      }
    }
    if (result.isEmpty) return null;
    return result;
  } catch (_) {
    return null;
  } finally {
    db?.dispose();
  }
}

/// `to` 自己或它最近存在的祖先（预检时目标可能还不存在）。
Future<String?> _nearestExistingPath(String path) async {
  var current = path;
  while (current.isNotEmpty) {
    try {
      if (await FileSystemEntity.type(current, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return current;
      }
    } catch (_) {
      // 权限失败：继续向上找；全都不可读就返回 null（未知）。
    }
    final parent = p.dirname(current);
    if (parent == current) return null;
    current = parent;
  }
  return null;
}

/// 生产探针：绝对路径优先（`adb shell` 的 `$PATH` 甚至为空），失败再试 `df`。
Future<int> _defaultMigrationSpaceProbe(String probePath) async {
  final absolute = await _runDf('/system/bin/df', probePath);
  if (absolute >= 0) return absolute;
  return _runDf('df', probePath);
}

Future<int> _runDf(String executable, String probePath) async {
  try {
    final result = await Process.run(executable, <String>['-k', probePath]);
    if (result.exitCode != 0) return -1;
    final stdout = result.stdout;
    return _parseDfAvailableBytes(
        stdout is String ? stdout : stdout.toString());
  } catch (_) {
    return -1;
  }
}

int _parseDfAvailableBytes(String output) {
  final lines = output
      .split(RegExp(r'[\r\n]+'))
      .where((line) => line.trim().isNotEmpty)
      .toList();
  if (lines.length < 2) return -1;
  final parts = lines[1].trim().split(RegExp(r'\s+'));
  if (parts.length < 4) return -1;
  final availableKib = int.tryParse(parts[3]);
  if (availableKib == null || availableKib < 0) return -1;
  return availableKib * 1024;
}

/// 迁移当前所处的阶段。
enum DownloadMigrationPhase {
  /// 迁移前的元数据预扫：只统计字节，不动文件、不删源。
  ///
  /// 079 P0-7：不新增这个值就只能借用 [copying]，UI 会显示"正在复制"而
  /// 实际在统计，属于说假话。
  scanning,

  /// 预扫已结束，正在完成空间、数据库和目标目录前置检查。
  preparing,

  /// 默认模式的第一阶段：把内容复制到新目录，**旧目录一个条目都不删**。
  copying,

  /// 默认模式的第二阶段：复制已全部成功，回头清理旧目录。
  cleaningUp,

  /// 存储紧张模式：搬一本删一本，峰值占用最小。
  moving,
}

/// 迁移过程中的进度快照。
class DownloadMigrationProgress {
  const DownloadMigrationProgress({
    required this.completed,
    required this.total,
    required this.currentEntry,
    this.phase = DownloadMigrationPhase.moving,
    this.currentEntryBytes = 0,
    this.currentEntryTotalBytes = 0,
    this.processedBytes = 0,
    this.totalBytes = 0,
    this.monotonicFloor,
  });

  /// 111 · 单调下限（0..1）。
  ///
  /// controller 用它把「本帧算出来的比例」钳到历史最大值 —— 多 worker 并发时
  /// `currentEntryBytes` 会在不同 worker 的在飞值之间跳，导致进度条头一前一后抖。
  ///
  /// `null` = 不钳制（默认，构造方不需要关心）。
  /// 非 null 且大于本帧 `fraction` 时，[fraction] 返回它。
  final double? monotonicFloor;

  /// 复制一份，只替换 [monotonicFloor]。
  DownloadMigrationProgress copyWithMonotonicFraction(double floor) =>
      DownloadMigrationProgress(
        completed: completed,
        total: total,
        currentEntry: currentEntry,
        phase: phase,
        currentEntryBytes: currentEntryBytes,
        currentEntryTotalBytes: currentEntryTotalBytes,
        processedBytes: processedBytes,
        totalBytes: totalBytes,
        monotonicFloor: floor,
      );

  /// 复制一份，只替换 [currentEntry]。
  ///
  /// 125：4 个 worker 各自报「自己正在搬的条目名」到同一个字段，UI 就会在
  /// 两条名字之间来回闪。controller 用这个把显示名锁到「上一次条目完成时的
  /// 那个名字」，只在 `completed` 变化时才换 —— 稳定、且仍有上下文。
  DownloadMigrationProgress copyWithCurrentEntry(String name) =>
      DownloadMigrationProgress(
        completed: completed,
        total: total,
        currentEntry: name,
        phase: phase,
        currentEntryBytes: currentEntryBytes,
        currentEntryTotalBytes: currentEntryTotalBytes,
        processedBytes: processedBytes,
        totalBytes: totalBytes,
        monotonicFloor: monotonicFloor,
      );

  /// 当前阶段内已处理的**文件数**（含跳过与失败的条目里的文件）。
  ///
  /// 单位由 owner 定死为「文件数」：快路径报 `doneFiles`，条目级路径在预扫
  /// 时逐文件 stat 过一遍，用的也是文件数。**不是条目数** —— 早期条目级路径
  /// 报的是 `entries.length`，导致 UI 把 30,731 个文件说成"项"。
  final int completed;

  /// 当前阶段内待处理的**文件总数**（目录不计）。
  ///
  /// 预扫被 8 秒预算截断时它是**下界**：缺预扫的条目在 worker 补扫后才把
  /// 数量补进来（只增不减），最后一帧一定等于真实文件总数。
  ///
  /// ## 与「条目口径」并存是**有意**的，不要统一掉
  ///
  /// 同一次迁移里两套口径同时存在，各有各的消费者：
  ///
  /// - **文件数**（这里的 [total] / [completed]）：只管**进度条**。四条路径
  ///   （`_copyThenCleanUp`、`_moveEntryByEntry`、整目录 rename、
  ///   `copyDirectoryContents`）全部按文件计。
  /// - **条目数**（[DownloadMigrationResult.movedEntries] /
  ///   `skippedEntries`、`FastCopyResult.completedEntries`）：管**续跑集合、
  ///   清理复核、"已转移 N 项数据"**。它们的名字里带 `entries`，一个都没改
  ///   名 —— 改成文件数会让 pending 的失败/待清理集合语义全变（那是按条目
  ///   授权的），清理阶段也会按文件去复核。
  ///
  /// 用户可见的文案也是两种口径并存的：迁移进度条说"个文件"，
  /// `app_settings.dart` 的"已转移 N 项数据"仍是条目数（"项"是故意留的）。
  ///
  /// 想"统一口径"之前先问这个数字给谁用：给进度条用 —— 文件数；
  /// 给"搬过去多少本"用 —— 条目数。两边的口径都有测试钉着，改一边会立刻红。
  final int total;

  /// 正在处理的条目名，用于进度文案。
  final String currentEntry;

  final DownloadMigrationPhase phase;

  /// 当前条目已写字节（只用于当前文件平滑参考，不重算整体比例）。
  final int currentEntryBytes;

  /// 当前条目总字节。
  final int currentEntryTotalBytes;

  /// 任务级累计已处理字节（单调不减，079 P0-7）。
  ///
  /// 口径：已完成条目字节 + 在飞文件已写字节；**跳过的条目也计入**
  /// （它们不会再搬一次），**失败的条目不计入**（下次还要重试）。
  final int processedBytes;

  /// 任务总字节；`<= 0` 表示未知（预扫被预算截断或读失败）。
  ///
  /// **不得**为了"看起来有速度"而伪造这个值：未知时上层显示"计算中"是
  /// 诚实的，伪造会得到一条先假后跳的 ETA。
  final int totalBytes;

  /// 0..1 的整体完成比例。
  ///
  /// 默认模式把 90% 的进度给"复制"、10% 给"清理"，这样进度条**单调递增**，
  /// 不会在阶段切换时从 100% 掉回 0%。
  ///
  /// ## 109：**按字节算，不按条目数**（真 bug 修复）
  ///
  /// 旧实现是 `completed / total`（**条目数**）。但条目大小极不均匀 ——
  /// 本机实测 52 个条目：最大 69,023 KB、最小 4 KB，**差 1.7 万倍**。
  /// 用户观察到「进度条前半段偏慢、后半段突然变快」，用真实数据算出来是：
  ///
  /// | 进度条显示 | 实际已搬字节 |
  /// |---|---|
  /// | 10% | 15.9% |
  /// | 25% | 25.3% |
  /// | **50%** | **67.9%** |
  /// | 75% | 83.2% |
  /// | 90% | 91.1% |
  ///
  /// 即「条到 50% 时其实已经搬了 68%」，用户看到的是**低估前半段、高估后半段**。
  /// 而且界面上 `_byteTotalsText` 早就用字节显示「已传 380 MB / 632 MB」——
  /// **文案是字节、条是条目数**，两者天然不同步。
  ///
  /// 现在改成：**有字节就按字节**（`processedBytes / totalBytes`），
  /// `totalBytes <= 0`（预扫超预算/读失败）才回落到条目数，保持旧行为。
  ///
  /// ### 为什么字节口径天然单调
  ///
  /// `processedBytes` 的口径（079 P0-7）：已完成条目字节 + 在飞文件已写字节；
  /// **跳过也计入**（不会再搬）、**失败不计入**（下次重试）。
  /// 因此它只增不减，进度条不会倒退。
  ///
  /// ### 观感取舍
  ///
  /// **必须带上在飞字节 `currentEntryBytes`**（109b 修）：
  /// `processedBytes` 只在**条目完成时**累加（`download_directory_migration.dart:3350`），
  /// 搬运一个 69 MB 的大条目期间它一动不动。若 `fraction` 只用 `processedBytes`，
  /// 进度条会在每个大条目上**卡住整整数秒**（用户实测反馈「进度条有点卡」）。
  ///
  /// `currentEntryBytes` 是当前条目已写字节，两者相加才是「真实已搬字节」。
  /// 二者叠加后仍单调：条目完成时 `processedBytes` 加上整条、`currentEntryBytes`
  /// 归零，总和连续。
  double get fraction {
    if (total <= 0) {
      return switch (phase) {
        DownloadMigrationPhase.scanning ||
        DownloadMigrationPhase.preparing =>
          0,
        _ => 1,
      };
    }
    // 复制阶段：**字节口径，且必须带上在飞字节**（109b）。
    final copyLocal = totalBytes > 0
        ? ((processedBytes + currentEntryBytes) / totalBytes).clamp(0.0, 1.0)
        : (completed / total).clamp(0.0, 1.0);
    // 清理阶段：**必须**继续用计数（而非字节）。
    //
    // 109 踩过的坑：清理阶段 `processedBytes == totalBytes`（字节在复制阶段就搬满了），
    // 若沿用字节口径 ⇒ `local == 1.0` ⇒ `0.9 + 1.0 * 0.1 == 1.0`，
    // 进度条会在清理**一开始**就跳到 100%，然后卡在那里等清理跑完
    // （实测清理 487 ms，占端到端 10.2%）。
    // 而清理阶段的 `completed/total` 是「已删源文件数 / 待清理文件数」（单位与
    // copy 段一致，都是文件），正好是这一段的真实进度。
    final cleanLocal = (completed / total).clamp(0.0, 1.0);
    final raw = switch (phase) {
      // 预扫阶段还没开始搬：比例必须是 0，不能借用 copying 的权重。
      DownloadMigrationPhase.scanning => 0.0,
      DownloadMigrationPhase.preparing => 0.0,
      // 112：权重 0.9/0.1 → **0.8/0.2**。
      //
      // 旧权重是按「copy 占 90%、cleanup 占 10%」定的，那是 sendfile 之前的事
      // （copy 4,265 + cleanup 487 = 89.8% / 10.2%）。
      // sendfile 把 copy 压到 1,801 后，实测占比变成：
      //   copy 1,801 / 2,301 = 78.3%；cleanup 487 / 2,301 = 21.2%
      // 仍用 0.9/0.1 会让清理段只用 10% 的条长走完 21% 的实际时长 ⇒
      // 用户感觉「最后收尾那一段没了」（0.49 秒刷地过去）。
      //
      // 0.8/0.2 与当前数据集实测比例基本对齐（78.3/21.2），清理段可见时间翻倍。
      DownloadMigrationPhase.copying => copyLocal * 0.8,
      DownloadMigrationPhase.cleaningUp => 0.8 + cleanLocal * 0.2,
      // 低存储模式边搬边删，字节口径即真实进度。
      DownloadMigrationPhase.moving => copyLocal,
    };
    // 111：有单调下限时取较大者（防多 worker 在飞字节互相覆盖导致回退）。
    final floor = monotonicFloor;
    if (floor != null && floor > raw) {
      return floor.clamp(0.0, 1.0);
    }
    return raw;
  }
}

/// 元数据预扫的时间预算（079 P0-7）。
///
/// 大库/SD 卡上元数据遍历也可能 10s+；超预算就放弃 `totalBytes`（置 0）继续
/// 迁移 —— "未知"比"卡住开始"好。测试可改小以稳定命中"超预算 → 0"。
@visibleForTesting
Duration debugDownloadMigrationScanBudget = const Duration(seconds: 8);

/// 预扫里**真正落到磁盘递归**的条目数（测试 seam）。
///
/// P8 起总量统一来自 [scanEntryForCopy]：每扫一个条目 +1。没有这条计数器，
/// 只能靠耗时判断"是否真的扫了磁盘"，测试会抖动。生产代码不读它。
@visibleForTesting
int debugMigrationScanStatCalls = 0;

/// 复制阶段为拿源文件大小而回退 `File.length()` 的次数（P5 测试 seam）。
///
/// 生产迁移的 `_copyThenCleanUp` 会先 `scanEntryForCopy` 拿到每个文件的
/// 相对路径大小，复制阶段直接用这份 map；这个计数应恒为 0。只有调用方
/// **没有**给 `fileSizes`（例如 `copyDirectoryContents` / 单文件调试入口）
/// 时才逐文件回退一次 stat。生产代码不读它。
@visibleForTesting
int debugMigrationCopyFileStatCalls = 0;

/// 095 刀 A：[_entityBytes] 被调用的次数（测试 seam）。
///
/// P8 起生产迁移的预扫与复制都走 [scanEntryForCopy]/缓存，只有续跑跳过项
/// 缺少缓存、或 `copyDirectoryContents` 这类旧入口才会走 [_entityBytes]。
/// 生产代码不读它。
@visibleForTesting
int debugMigrationEntityBytesCalls = 0;

/// 迁移结束后「目标根里的 download.db」是否与源库对得上（088）。
///
/// 迁移的条目列表**刻意排除 `download.db`**（它由调用方 seed 或整目录 rename
/// 携带）。这个枚举就是那条契约的终局校验结果：没有它，一次"目录全到了、库
/// 没到"的迁移会以 `failures == []` 报成功，UI 也看不出区别。
enum DownloadDatabaseStatus {
  /// 调用方未要求校验（`copyDirectoryContents` 等非迁移路径）。
  notChecked,

  /// 源库不存在或无记录：没有记录要保护，迁移不承担库的搬运。
  notApplicable,

  /// 目标库存在且行数 >= 源库行数。
  ok,

  /// 源有记录、目标库不存在。
  missing,

  /// 目标库存在但行数 < 源库行数。
  behind,

  /// 读取异常，无法判定（库损坏 / 打不开 / 无 download 表）。
  unreadable,
}

/// 一次迁移的结果。
class DownloadMigrationResult {
  const DownloadMigrationResult({
    required this.movedEntries,
    required this.skippedEntries,
    required this.failures,
    required this.stopped,
    this.failedNames = const <String>[],
    this.cleanupPendingNames = const <String>[],
    this.allowCopyFallback = true,
    this.spaceReason = 'ok',
    this.emptyShellDetected = false,
    this.databaseStatus = DownloadDatabaseStatus.notChecked,
    this.sourceDatabaseRetained = false,
    this.sourceDatabaseRows,
  });

  /// 本次真正搬过去的条目数。
  final int movedEntries;

  /// 目标目录里已存在、因而跳过的条目数（续传时大量出现）。
  final int skippedEntries;

  /// 失败条目的描述，形如 `目录名: 原因`。
  final List<String> failures;

  /// 是否因 [migrateDownloadEntries] 的 `shouldStop` 返回 true 而提前结束。
  final bool stopped;

  /// 失败条目的 **basename**（不含路径），与 [failures] 的人类可读文案分开。
  ///
  /// 为什么要单独一份：`failures` 是 `'名字: 原因'`，而名字里本身可能含
  /// `': '` —— 解析文案去拿名字一定会错。持久化"下次优先重试谁"必须用这份。
  final List<String> failedNames;

  /// 已经复制/跳过成功、但因失败或中断**尚未清理**的条目 basename。
  ///
  /// 这份清单是"只重试失败项"能成立的前提：只记住失败项会漏掉"上次已复制
  /// 成功、源还没删"的条目，它们会永久留成双份（078 §P0-1 R1）。
  final List<String> cleanupPendingNames;

  /// 本次迁移是否允许「rename 失败后复制」的兜底（082 P0）。
  ///
  /// 默认 [true]：既有调用点（controller / 测试）不传也不会破。只有
  /// [migrateDownloadEntries] 的 move 模式入口预检能把它改成 `false`
  /// （空间不足或未知），此时 rename 失败会**报错保源**而不是复制。
  /// copy 模式与整目录 rename 路径不产生 `spaceCheck`，固定 `true`。
  final bool allowCopyFallback;

  /// 空间预检结论：`'ok'` / `'insufficient_for_fallback'` / `'unknown'` /
  /// `'not_applicable'`（copy 模式或整目录 rename：不存在"回退复制"）。
  final String spaceReason;

  /// 是否因检测到"空壳"（源非空、目标 0 文件）而中止了后续搬移（082 P3）。
  ///
  /// 中止只能压到"当前并发批"，不会回滚已完成的条目。
  final bool emptyShellDetected;

  /// 目标库相对源库的终局状态（088）。
  ///
  /// 默认 [DownloadDatabaseStatus.notChecked]：既有 16 处测试闭包与
  /// `copyDirectoryContents` 不需要改构造参数。迁移路径由
  /// `_finishMigrationResult` 统一写入明确状态。
  final DownloadDatabaseStatus databaseStatus;

  /// 库侧是否已经"不需要再处理"。
  ///
  /// **只认 `ok` / `notApplicable`**（088 复查 P2-1）：`notChecked` 表示
  /// 调用方没有要求校验（`copyDirectoryContents` 等非迁移路径），不等于
  /// "库已到位"。迁移的每个成功出口都会写明确状态，所以严格判据不会误伤
  /// 生产迁移；反过来，任何绕过 gate 的迁移结果都必须保留 pending。
  bool get databaseSettled =>
      databaseStatus == DownloadDatabaseStatus.notApplicable ||
      databaseStatus == DownloadDatabaseStatus.ok;

  /// 收尾时源根 `download.db` 是否**仍留在旧目录**。
  ///
  /// copy 模式与「move 逐条目」都不会搬也不会删它（条目列表排除 `download.db`，
  /// 见 T9），所以收尾时它大概率还在。旧目录里那份是**迁移前的记录副本**：
  /// 用户删掉旧目录就永久失去了它，而三态判定（[downloadEntriesState]）按设计
  /// 忽略 `download.db`，会报 `empty`。两者必须由调用方一起读，不能只看 `empty`。
  final bool sourceDatabaseRetained;

  /// 收尾时源库的行数；`null` = 库在但读不出（损坏 / 权限），或没有探测。
  final int? sourceDatabaseRows;

  /// 报「完成」时**必须一起说出去**的保留意见；`null` = 没有保留意见。
  ///
  /// 存在的理由：`databaseSettled == true` 只说明**新根**的记录到位了，它不等于
  /// "旧目录可以随手删"。这条文案把"旧目录里还有一份迁移前的库"这件事说清楚，
  /// 并给出可执行的前置条件（确认新根列表正常再删）。
  String? get completionCaveat {
    if (!sourceDatabaseRetained) {
      return null;
    }
    final rows = sourceDatabaseRows;
    return '旧目录仍保留 download.db（${rows == null ? '行数未知' : '$rows 行'}）：'
        'copy 模式不搬也不删源库，旧目录里那份是迁移前的记录副本。'
        '删除旧目录前请先确认新目录的下载列表完整。';
  }

  /// [completionCaveat] 的**一行短版**，给通知栏用（MF-3）。
  ///
  /// 通知详情只能是一行（折叠态），所以不能直接塞三句话的 [completionCaveat]；
  /// 但**关键短语 `旧目录仍保留 download.db` 必须逐字保留** —— 它同时是
  /// 测试与用户识别这件事的锚点。与长版同源（同一组字段），不会漂移。
  String? get completionCaveatBrief {
    if (!sourceDatabaseRetained) {
      return null;
    }
    final rows = sourceDatabaseRows;
    return '旧目录仍保留 download.db（${rows == null ? '行数未知' : '$rows 行'}），'
        '删旧目录前请先确认新目录列表完整';
  }

  bool get hasFailures => failures.isNotEmpty;

  /// 只改迁移结果里可变的几个字段；库闸门追加失败项时用。
  DownloadMigrationResult copyWith({
    int? movedEntries,
    int? skippedEntries,
    List<String>? failures,
    bool? stopped,
    List<String>? failedNames,
    List<String>? cleanupPendingNames,
    bool? allowCopyFallback,
    String? spaceReason,
    bool? emptyShellDetected,
    DownloadDatabaseStatus? databaseStatus,
    bool? sourceDatabaseRetained,
    int? sourceDatabaseRows,
  }) =>
      DownloadMigrationResult(
        movedEntries: movedEntries ?? this.movedEntries,
        skippedEntries: skippedEntries ?? this.skippedEntries,
        failures: failures ?? this.failures,
        stopped: stopped ?? this.stopped,
        failedNames: failedNames ?? this.failedNames,
        cleanupPendingNames: cleanupPendingNames ?? this.cleanupPendingNames,
        allowCopyFallback: allowCopyFallback ?? this.allowCopyFallback,
        spaceReason: spaceReason ?? this.spaceReason,
        emptyShellDetected: emptyShellDetected ?? this.emptyShellDetected,
        databaseStatus: databaseStatus ?? this.databaseStatus,
        sourceDatabaseRetained:
            sourceDatabaseRetained ?? this.sourceDatabaseRetained,
        sourceDatabaseRows: sourceDatabaseRows ?? this.sourceDatabaseRows,
      );
}

/// 源目录里"还有没有待迁移条目"的三态判定。
///
/// 旧实现只有一个 `bool`（读失败一律 `false`），于是 SD 卡拔出、权限丢失这类
/// **读不到**的情况会被当成"已搬完"，续传记录被清掉、用户再也看不到入口。
/// 三态把"确认空"与"无法确认"分开，调用方必须区别对待。
enum DownloadEntriesState {
  /// 确认没有待迁移条目（只剩 `download.db` / 通往目标的路径）。
  empty,

  /// 还有条目没搬走。
  pending,

  /// 无法确认（源不存在且父目录也不存在、权限/IO 异常）。
  ///
  /// **不得**当成空：宁可在 UI 上多提示一次"未完成"，也不能丢掉续传记录。
  unknown,
}

/// 读 [rootPath]/download.db 的下载记录数；库不存在 / 打不开 / 表不存在返回 null。
///
/// 只读打开：迁移期间活动库可能正握着同一个文件，创建式打开会改写/建表。
/// `null` 与 `0` **必须可区分**：前者是"没有库/读不了"，后者是"库在、但一条
/// 记录都没有"。088 的终局校验靠这个区分 `missing` 与 `behind`。
///
/// 生产与测试共用，不加 `@visibleForTesting`。
Future<int?> downloadDatabaseRowCount(String rootPath) async {
  final probe = await _probeDownloadDatabase(rootPath);
  return probe.kind == _DownloadDatabaseProbeKind.readable ? probe.rows : null;
}

/// 库探测的三种结论。
///
/// 公开的 [downloadDatabaseRowCount] 把 `missing` / `unreadable` 都压成 `null`
/// （步骤 1 的契约）；迁移 gate 需要把"目标没有库"与"目标库损坏"分开，才能
/// 分别报 `missing` / `unreadable`，所以内部保留这个更细的探测。
enum _DownloadDatabaseProbeKind { missing, readable, unreadable }

class _DownloadDatabaseProbe {
  const _DownloadDatabaseProbe(this.kind, [this.rows]);

  final _DownloadDatabaseProbeKind kind;
  final int? rows;
}

Future<_DownloadDatabaseProbe> _probeDownloadDatabase(String rootPath) =>
    runMigrationIo(() => _probeDownloadDatabaseHere(rootPath));

Future<_DownloadDatabaseProbe> _probeDownloadDatabaseHere(
    String rootPath) async {
  final normalized = _normalize(rootPath);
  if (normalized.isEmpty) {
    return const _DownloadDatabaseProbe(_DownloadDatabaseProbeKind.missing);
  }
  final dbFile = File(p.join(normalized, kDownloadDatabaseFileName));
  try {
    if (!await dbFile.exists()) {
      return const _DownloadDatabaseProbe(_DownloadDatabaseProbeKind.missing);
    }
  } catch (_) {
    return const _DownloadDatabaseProbe(_DownloadDatabaseProbeKind.unreadable);
  }
  Database? db;
  try {
    db = sqlite3.open(dbFile.path, mode: OpenMode.readOnly);
    final rows = db.select('select count(*) as c from download;');
    final value = rows.isEmpty ? 0 : rows.first['c'];
    return _DownloadDatabaseProbe(
      _DownloadDatabaseProbeKind.readable,
      value is num ? value.toInt() : 0,
    );
  } catch (_) {
    // 库损坏 / 没有 download 表 / 权限不足：调用方按"无法判定"处理，
    // **绝不**当成 0 行（0 行会诱使上层用 seed 覆盖一份可能更大的库）。
    return const _DownloadDatabaseProbe(_DownloadDatabaseProbeKind.unreadable);
  } finally {
    db?.dispose();
  }
}

/// 把 [from] 里的 `download.db` **复制**到 [to]，源文件保留。
///
/// 这是迁移的第一步，也是"先切路径、再搬数据"能成立的前提：
/// 新目录拿到一份完整的记录后立刻可用，之后即使搬漫画失败或被中断，
/// 也只是一部分漫画还没到位，**记录不会丢**。
/// 源库刻意不删，直到用户确认整批数据都在新目录里。
/// 092 步骤 2：计时归入 `db` 段（与 [_finishMigrationResult] 的闸门共用计数器，
/// 两者是"库到位"这件事的两半：先在 controller 里 seed，再在引擎里 gate）。
///
/// 判据与返回值全部留在 [_seedDownloadDatabaseUnmeasured]，这里只包一层。
Future<bool> seedDownloadDatabase({
  required String from,
  required String to,
}) {
  return _timedBy(
    downloadMigrationTimingProbe.recordDb,
    () => _seedDownloadDatabaseUnmeasured(from: from, to: to),
  );
}

Future<bool> _seedDownloadDatabaseUnmeasured({
  required String from,
  required String to,
}) async {
  final sourcePath = _normalize(from);
  final targetPath = _normalize(to);
  if (sourcePath.isEmpty || targetPath.isEmpty || sourcePath == targetPath) {
    return false;
  }
  final sourceDb = File(p.join(sourcePath, kDownloadDatabaseFileName));
  if (!await sourceDb.exists()) {
    return false;
  }
  final target = Directory(targetPath);
  if (!await target.exists()) {
    await target.create(recursive: true);
  }
  // 088 步骤 5：seed 必须幂等。
  //
  // 续跑场景里目标库可能已经比源库更新（用户在目标目录继续下载过）。无条件
  // "改名备份 + 覆盖"会把新库降级成 `.bak-*`、换上旧库 —— 又一次静默回退。
  // 只有目标确实更旧或为空时才允许覆盖；源/目标任一方读不出来时保持旧行为
  //（备份后覆盖），因为"读不出来"不能当成"目标更新"。
  final sourceRows = await downloadDatabaseRowCount(sourcePath);
  final targetRows = await downloadDatabaseRowCount(targetPath);
  if (sourceRows != null &&
      targetRows != null &&
      targetRows >= sourceRows &&
      targetRows > 0) {
    return true;
  }
  final targetDbPath = p.join(targetPath, kDownloadDatabaseFileName);
  // 43 号：**覆盖前先把目标原有的 db 改名备份**。
  //
  // `File.copy` 是无条件覆盖 —— 目标原有的记录会被**整个抹掉**，而它的漫画目录
  // 还在 ⇒ 那些内容立刻变成孤儿（文件在、记录没了、列表里再也看不到）。
  // 这正是 41 号那个"读不了"故障的**镜像版本**，而且此前**事前事后都没有提示**。
  //
  // 为什么用"自动改名备份"而不是"弹确认"：与既有的数据哲学一致
  //（改名保留、不删除 —— 见 40 号对残留旧库的处理），且不需要用户做决定。
  //
  // ⚠️ 备份失败时**不执行覆盖**、把异常抛给调用方 —— 宁可这次迁移没开始，
  // 也不要静默丢掉记录（调用方会弹窗告知并保持配置不变）。
  //
  // 088 收尾：复制改为**原子发布**。整文件复制方向不变（保留 schema/索引/所有
  // 列），但不再直接写到正式名 —— 中途失败/被杀会留下半截库，而半截库在
  // 下一次启动时会被当成"目标已有记录"用起来。
  //
  // 顺序固定：先复制到同目录的 `.part`（同卷才能 rename）→ 只读校验 → 校验
  // 通过后才动旧库 → rename 发布。**旧库的改名必须排在校验之后**：反过来的话
  // 校验失败时旧库已经让位，目标目录就变空了，回退也没有可用的库。
  final partPath = '$targetDbPath.part';
  final partFile = File(partPath);
  try {
    if (await partFile.exists()) {
      await partFile.delete(); // 上次中断的残留，绝不能被当成这次的结果
    }
    await sourceDb.copy(partPath);
    final problem = await _verifySeededDatabase(
      partPath: partPath,
      expectedRows: sourceRows,
    );
    if (problem != null) {
      await _deleteQuietly(partFile);
      LogManager.addLog(
        LogLevel.error,
        'DownloadMigration',
        '下载记录复制校验失败，未覆盖目标库（${p.basename(targetPath)}）：$problem',
      );
      return false;
    }
    final targetDb = File(targetDbPath);
    if (await targetDb.exists()) {
      await targetDb.rename(_uniqueMigrationBackupPath(targetDbPath));
    }
    await partFile.rename(targetDbPath);
    return true;
  } catch (e) {
    await _deleteQuietly(partFile);
    LogManager.addLog(
      LogLevel.error,
      'DownloadMigration',
      '下载记录复制失败（${p.basename(targetPath)}）：$e',
    );
    return false;
  }
}

/// 校验 seed 出来的 `.part`：能否只读打开、`integrity_check` 是否为 ok、
/// `download` 行数是否等于源库。
///
/// 返回 `null` = 通过；非 null = 原因（写日志用，不含完整路径）。
///
/// 行数基准用复制**之前**量到的 [expectedRows]：源库此刻可能正被别的进程写，
/// 复制完再量一次源会是另一个数，比出来的结论没有意义。
Future<String?> _verifySeededDatabase({
  required String partPath,
  required int? expectedRows,
}) =>
    runMigrationIo(() => _verifySeededDatabaseHere(partPath, expectedRows));

String? _verifySeededDatabaseHere(String partPath, int? expectedRows) {
  Database? db;
  try {
    db = sqlite3.open(partPath, mode: OpenMode.readOnly);
    final integrity = db.select('pragma integrity_check;');
    final verdict = integrity.isEmpty ? null : integrity.first.values.first;
    if (verdict != 'ok') {
      return 'integrity_check=$verdict';
    }
    final rows = db.select('select count(*) as c from download;');
    final actual = rows.isEmpty ? 0 : rows.first['c'];
    final count = actual is num ? actual.toInt() : 0;
    // 源库读不出行数时（复制前就没量到），退回"至少能打开且有 download 表"。
    // 这已经比旧行为强：旧行为连打开都不验，坏源会原样变成"目标库"。
    if (expectedRows != null && count != expectedRows) {
      return '行数 $count/$expectedRows';
    }
    return null;
  } catch (e) {
    return '无法只读打开（${_describe(e)}）';
  } finally {
    db?.dispose();
  }
}

/// 删文件，失败不抛。用于清理 `.part`：清不掉只是留个残留，不影响正式库。
Future<void> _deleteQuietly(File file) async {
  try {
    if (await file.exists()) {
      await file.delete();
    }
  } catch (_) {
    // 忽略：残留的 `.part` 下次 seed 开头会被再删一次。
  }
}

/// 迁移备份用的时间戳：**精确到秒**。
///
/// 只到日期的话，同一天执行两次会撞名 —— 而"改名"若覆盖了同名备份，
/// 上一次的备份就丢了。
String _migrationBackupStamp(DateTime now) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${now.year}${two(now.month)}${two(now.day)}'
      '-${two(now.hour)}${two(now.minute)}${two(now.second)}';
}

/// 给 [dbPath] 找一个**不存在**的备份路径（`<db>.bak-<时间戳>[-N]`）。
///
/// 时间戳到秒，但同一秒内重跑仍可能撞名；后缀递增保证**任何情况下都不会
/// 覆盖已有备份** —— 备份的唯一价值就是"还能找回来"，覆盖它就等于没有备份。
String _uniqueMigrationBackupPath(String dbPath) {
  final base = '$dbPath.bak-${_migrationBackupStamp(DateTime.now())}';
  if (!File(base).existsSync()) {
    return base;
  }
  for (var i = 2; i < 1000; i++) {
    final candidate = '$base-$i';
    if (!File(candidate).existsSync()) {
      return candidate;
    }
  }
  return '$base-${DateTime.now().microsecondsSinceEpoch}';
}

// ---------------------------------------------------------------------------
// 081 P0：整目录 rename 快路径
// ---------------------------------------------------------------------------

/// 整目录 rename 的目标旁路名：与目标同级、同卷（§5.2）。
///
/// 复用迁移残留后缀：扫描器与 `_cleanupPartialArtifacts` 已经把它当迁移残留，
/// 且后者只扫目标**内部**，不会误删这个同级目录。
String wholeRenameBackupPath(String targetPath) =>
    '$targetPath$kDownloadMigrationPartialSuffix';

/// 目标根里允许存在的条目（§5.1-6 + 085 B7）。
///
/// `.bak-*` 必须放行：第 4 步会把源旧库改名成
/// `download.db.bak-<stamp>` 留在新根里；不认它，下一次迁移的前置条件 6
/// 就**永久不满足**，快路径永远失效。
bool _isWholeRenameTargetEntry(String name) =>
    name == kNoMediaFileName ||
    name == kDownloadDatabaseFileName ||
    name.startsWith('$kDownloadDatabaseFileName.bak-');

/// 进程内「整目录 rename 窗口进行中」标志（085 B5 复查）。
///
/// 窗口从关闭活动库开始，到第 6 步重开库（或任一回滚路径）结束。窗口内任何
/// `DownloadManager.init()` 都会走到 [recoverDownloadMigrationWholeRenameMarker]：
/// 没有这个标志时，它会把**进行中**的 marker 当成崩溃现场 —— 尤其 step=2 的恢复
/// 会把 backup 改名回 `to`，让第 3 步核心 rename 必然 `ENOTEMPTY`。
///
/// 只在进程内有效：冷启动默认 false，崩溃自愈语义不变。
bool _wholeRenameInFlight = false;

/// 测试/诊断用：整目录窗口是否正在进行。
@visibleForTesting
bool get debugWholeRenameInFlight => _wholeRenameInFlight;

/// marker / 自愈里的目录存在性判断（异常一律按不存在处理）。
Future<bool> _directoryExistsSafe(String path) async {
  try {
    return await Directory(path).exists();
  } catch (_) {
    return false;
  }
}

/// 写 marker；返回 false 表示持久化失败（调用方决定是否继续）。
///
/// **不在这里写日志**：第 2–6 步之间禁止日志落盘（§11.1），marker 写失败由
/// 调用方在窗口外统一告警。
Future<bool> _writeWholeRenameMarker(DownloadWholeRenameMarker marker) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return await prefs.setString(
      kDownloadMigrationWholeRenamePrefsKey,
      jsonEncode(marker.toJson()),
    );
  } catch (_) {
    return false;
  }
}

Future<void> _clearWholeRenameMarker() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(kDownloadMigrationWholeRenamePrefsKey);
  } catch (_) {
    // 清不掉只会让下次启动多跑一次幂等自愈，不值得中断迁移。
  }
}

/// 给一个目录找一个不存在的同级备份名（不清空、不覆盖已有数据）。
String _uniqueSiblingBackupPath(String path) {
  final base = '$path.bak-${_migrationBackupStamp(DateTime.now())}';
  bool exists(String candidate) =>
      FileSystemEntity.typeSync(candidate, followLinks: false) !=
      FileSystemEntityType.notFound;
  if (!exists(base)) {
    return base;
  }
  for (var i = 2; i < 1000; i++) {
    final candidate = '$base-$i';
    if (!exists(candidate)) {
      return candidate;
    }
  }
  return '$base-${DateTime.now().microsecondsSinceEpoch}';
}

/// 第 3 步失败时把备份目录改回目标（§5.3）。
///
/// **不在这里写日志**：它可能在「活动库已关闭」的窗口内被调用（§11.1），
/// 由调用方在重开库之后统一告警。
Future<bool> _restoreWholeRenameTarget(String backup, String to) async {
  try {
    if (await Directory(to).exists()) {
      return false;
    }
    await Directory(backup).rename(to);
    return true;
  } catch (_) {
    return false;
  }
}

/// 把备份目录里的 `download.db.bak-*` 挪回目标（085 B7：备份也是用户数据）。
///
/// 目标已有同名文件时跳过（不覆盖），该份留在备份里随备份一起清理。
Future<void> _relocateDatabaseBackupsFromRenameBackup({
  required String to,
  required String backup,
}) async {
  try {
    final entries = await Directory(backup).list(followLinks: false).toList();
    for (final entity in entries) {
      if (entity is! File) {
        continue;
      }
      final name = p.basename(entity.path);
      if (!_isDownloadDatabaseBackupName(name)) {
        continue;
      }
      final destination = p.join(to, name);
      try {
        if (await File(destination).exists()) {
          continue;
        }
        await entity.rename(destination);
      } catch (_) {
        // 单份备份挪不动不阻断迁移：它还在备份目录里，由调用方决定清理时机。
      }
    }
  } catch (_) {}
}

/// 崩溃自愈：核心 rename 已完成，把活动库 / `.nomedia` 归位并清理备份。
///
/// 幂等：第 4 步可在任意位置重入（`backup/download.db` 还在就再搬一次，
/// 已搬走就只校验 `to/download.db` 存在）。返回 false 表示活动库没归位，
/// 此时**保留 backup 与 marker**，下次启动继续尝试。
Future<bool> _finishWholeRenameAfterCoreRename({
  required String to,
  required String backup,
}) async {
  final backupDbPath = p.join(backup, kDownloadDatabaseFileName);
  final targetDbPath = p.join(to, kDownloadDatabaseFileName);
  var dbSettled = false;
  try {
    // 088 复查 P0-1：第 4 步「谁大留谁」。
    //
    // 核心 rename 已完成时 `to/download.db` 通常是**源库本体**，但 seed 副本
    // 也可能比它更大（迁移窗口内目标根继续下载/写入过）。只凭
    // `targetRows > 0` 就保留目标，会在 seed 更大时把大库降级成 `.bak-*`。
    // 规则：目标行数 >= 备份行数（或备份不可读）才保留目标；备份有记录且
    // 更大时由备份上位；两边都不可用时保留现状（真正的库缺失由迁移出口的
    // `_finishMigrationResult` 兜底，不能在这里把内容误退回）。
    final targetRows = await downloadDatabaseRowCount(to);
    final backupRows = await downloadDatabaseRowCount(backup);
    final keepTarget = targetRows != null &&
        targetRows > 0 &&
        (backupRows == null || targetRows >= backupRows);
    final promoteBackup = !keepTarget && backupRows != null && backupRows > 0;
    final backupDb = File(backupDbPath);
    final targetDb = File(targetDbPath);
    if (promoteBackup) {
      if (await targetDb.exists()) {
        await targetDb.rename(_uniqueMigrationBackupPath(targetDbPath));
      }
      await backupDb.rename(targetDbPath);
      dbSettled = true;
    } else {
      if (await backupDb.exists()) {
        // 目标被保留（或两边都不可用）：备份一律改名留档，不删除；稍后由
        // _relocateDatabaseBackupsFromRenameBackup 挪回新根，成为 `.bak-*`。
        await backupDb.rename(_uniqueMigrationBackupPath(backupDbPath));
      }
      // keepTarget 为 true 时文件必然存在。两边都不可用时保持旧行为：文件
      // 存在就算归位（合法 0 行库不能永远卡住 marker）。
      dbSettled = keepTarget || await targetDb.exists();
    }
  } catch (e) {
    LogManager.addLog(
      LogLevel.warning,
      'DownloadMigration',
      '整目录迁移自愈：活动库归位失败，备份保留（${p.basename(backup)}）',
    );
    return false;
  }
  if (!dbSettled) {
    LogManager.addLog(
      LogLevel.warning,
      'DownloadMigration',
      '整目录迁移自愈：活动库缺失，备份保留（${p.basename(backup)}）',
    );
    return false;
  }
  try {
    final backupNoMedia = File(p.join(backup, kNoMediaFileName));
    final targetNoMedia = File(p.join(to, kNoMediaFileName));
    if (await backupNoMedia.exists() && !await targetNoMedia.exists()) {
      await backupNoMedia.rename(targetNoMedia.path);
    }
  } catch (_) {
    // `.nomedia` 归位失败只影响相册可见性，不阻断（§5.3 第 5 步）。
  }
  await _relocateDatabaseBackupsFromRenameBackup(to: to, backup: backup);
  try {
    await Directory(backup).delete(recursive: true);
  } catch (e) {
    LogManager.addLog(
      LogLevel.warning,
      'DownloadMigration',
      '整目录迁移自愈：备份清理失败，保留 ${p.basename(backup)}',
    );
  }
  return true;
}

/// 崩溃自愈的读点正文（085 B5）。
///
/// 由 `DownloadManager.init()` 在**打开活动库之前**调用：那时任何
/// `init()` 都还没在错误的根上新建空库，是唯一能安全改目录/改设置的时刻。
///
/// 返回一个短标签（`none` / `restored_target` / `finished` / `rolled_back` …）
/// 便于日志与单测断言；**不抛异常**，恢复失败只告警并保留 marker/备份。
///
/// 生产唯一调用点是 `DownloadManager.init()`（打开活动库之前）；测试直接调用。
Future<String> recoverDownloadMigrationWholeRenameMarker() async {
  // 窗口内 init 的读点：marker 是「进行中」而不是「崩溃现场」，必须原样跳过。
  // 不写日志（§11.1：窗口内禁止日志落盘），也不改 settings/目录。
  if (_wholeRenameInFlight) {
    return 'in_progress';
  }
  final SharedPreferences prefs;
  try {
    prefs = await SharedPreferences.getInstance();
  } catch (_) {
    return 'unreadable';
  }
  final raw = prefs.getString(kDownloadMigrationWholeRenamePrefsKey);
  if (raw == null) {
    return 'none';
  }
  final marker = DownloadWholeRenameMarker.tryParse(raw);
  if (marker == null) {
    await _clearWholeRenameMarker();
    LogManager.addLog(
        LogLevel.warning, 'DownloadMigration', '整目录迁移 marker 无法解析，已清除（备份目录未动）');
    return 'invalid';
  }

  final from = _normalize(marker.from);
  final to = _normalize(marker.to);
  final backup = _normalize(marker.backup);
  final targetExists = await _directoryExistsSafe(to);
  final sourceExists = await _directoryExistsSafe(from);
  final backupExists = await _directoryExistsSafe(backup);

  var action = 'none';
  var keepMarker = false;
  switch (marker.step) {
    case 2:
      // 只可能刚把 to 改名成 backup，核心 rename 一定还没做。
      if (!targetExists && backupExists) {
        final ok = await _restoreWholeRenameTarget(backup, to);
        action = ok ? 'restored_target' : 'restore_failed';
        keepMarker = !ok;
      } else if (!targetExists) {
        action = 'target_missing';
      }
    case 3:
      if (targetExists) {
        // 核心 rename 已过：补齐第 4–7 步。
        final ok =
            await _finishWholeRenameAfterCoreRename(to: to, backup: backup);
        action = ok ? 'finished' : 'finish_failed';
        keepMarker = !ok;
      } else if (backupExists) {
        final ok = await _restoreWholeRenameTarget(backup, to);
        action = ok ? 'restored_target' : 'restore_failed';
        keepMarker = !ok;
      } else {
        action = 'target_missing';
      }
    case 4:
      if (targetExists) {
        final ok =
            await _finishWholeRenameAfterCoreRename(to: to, backup: backup);
        action = ok ? 'finished' : 'finish_failed';
        keepMarker = !ok;
      } else if (sourceExists) {
        // 第 4 步失败已把 to 整体搬回 from，但 settings 可能还没来得及写回。
        final write = debugDownloadMigrationWriteDownloadRoot;
        if (write == null) {
          action = 'settings_writer_missing';
          keepMarker = true;
        } else {
          try {
            await write(from);
            action = 'rolled_back';
          } catch (_) {
            action = 'settings_write_failed';
            keepMarker = true;
          }
        }
      } else {
        action = 'target_missing';
      }
    case 5:
      if (targetExists) {
        final ok =
            await _finishWholeRenameAfterCoreRename(to: to, backup: backup);
        action = ok ? 'finished' : 'finish_failed';
        keepMarker = !ok;
      } else {
        action = 'target_missing';
      }
    default:
      action = 'ignored';
  }
  if (!keepMarker) {
    await _clearWholeRenameMarker();
  }
  final level = keepMarker ? LogLevel.warning : LogLevel.info;
  LogManager.addLog(level, 'DownloadMigration',
      '整目录迁移崩溃自愈：${marker.toLogLine()} action=$action');
  return action;
}

/// 尝试整目录 rename 快路径（081 P0）。
///
/// 返回非 null 表示**整条迁移已经完成**（调用方不得再预扫/逐条目）；
/// 返回 null 表示本函数没有留下任何副作用（或已完整回滚），调用方继续走
/// 原有的真实扫描 + 逐条目路径。
///
/// 目标为空时走简化路径：不写 marker、不做 backup 旁路，`dispose()` 后先删掉
/// 空目标再 `rename(from → to)`；rename 失败则重建空目标、重开活动库并返回
/// null 回退逐条目。
///
/// 失败语义严格按 §5.3：
/// - 第 2 步失败：重开库，无副作用；
/// - 第 3 步失败：`to` 由 `backup` 改回，重开库，无副作用；
/// - 第 4 步失败：**先把 `to` 整体 rename 回 `from`**，再写 `settings[22]=from`，
///   最后 `init()`；`backup` 原样保留并抛异常。
Future<DownloadMigrationResult?> _tryWholeDirectoryRename({
  required String sourcePath,
  required String targetPath,
  required List<FileSystemEntity> entries,
  required bool deleteSourceAsWeGo,
  required Set<String>? retryEntries,
  required Set<String>? cleanupEntries,
  required bool Function()? shouldStop,
  required void Function(DownloadMigrationProgress progress)? onProgress,
}) async {
  String? abortReason;
  void abort(String reason) => abortReason ??= reason;

  if (!deleteSourceAsWeGo) {
    abort('copy_mode');
  }
  if (_isInside(sourcePath, targetPath)) {
    abort('source_inside_target');
  }
  if (_isInside(targetPath, sourcePath)) {
    abort('target_inside_source');
  }
  if (entries.isEmpty) {
    abort('source_empty');
  }
  if ((retryEntries?.isNotEmpty ?? false) ||
      (cleanupEntries?.isNotEmpty ?? false)) {
    abort('retry_pending');
  }
  final lifecycle = downloadManagerLifecycle;
  if (lifecycle == null) {
    abort('no_lifecycle');
  }
  final writeDownloadRoot = debugDownloadMigrationWriteDownloadRoot;
  if (writeDownloadRoot == null) {
    abort('no_settings_writer');
  }
  // §5.1-11 **修订（088 收官后）**：活动库必须开在**源**根上，而不是目标根。
  //
  // 旧条件要求 `lifecycle.path == to`，前提是"先切 settings[22] 再搬"。那套
  // 顺序已经被用户规则「搬完才切」撤销：设置页与任务壳都改成迁移**跑完且库
  // 到位之后**才写 `settings[22]`。于是迁移期间 `settings[22]` 指向 `from`、
  // `lifecycle.path == from`，旧条件对**每一次首次迁移**必然不成立 —— 快路径
  // 被永久关死，只能退回逐条目（470 目录实测 322 s，而整目录 rename 18 s）。
  //
  // 这个条件原本要防的是「init() 开错库」。搬完才切之后，正确的接缝变成两步：
  // 1. 进窗口前活动库必须开在 `from`（关掉的必须是我们要搬的那个库）；
  // 2. 窗口末尾由本函数**自己**先写 `settings[22]=to` 再 `init()`（见第 6 步）。
  // 所以这里只要求"指向源根"，`sourcePath` 为空（未知）时放行 —— 那种情况下
  // 没有可比对的值，真正的保障落在第 6 步的"先写设置再开库"上。
  final lifecycleRoot = _normalize(lifecycle?.path ?? '');
  if (lifecycle != null &&
      lifecycleRoot.isNotEmpty &&
      lifecycleRoot != sourcePath) {
    abort('path_not_switched');
  }
  if (abortReason != null) {
    downloadRenameDiagnostics.recordWholeDirectoryRenameAbort(abortReason!);
    return null;
  }
  final activeLifecycle = lifecycle!;
  final activeWriter = writeDownloadRoot!;

  final backupPath = wholeRenameBackupPath(targetPath);

  // §5.1-6 / §5.1-7：目标必须「为空、或只含 .nomedia / download.db / .bak-*」，
  // 且不能有未提交事务（有 journal/WAL 时绝不挪目录）。空目标走上面的简化路径。
  final List<FileSystemEntity> targetEntries;
  try {
    targetEntries =
        await Directory(targetPath).list(followLinks: false).toList();
  } catch (_) {
    downloadRenameDiagnostics
        .recordWholeDirectoryRenameAbort('target_unreadable');
    return null;
  }
  if (targetEntries.isEmpty) {
    // 空目标：没有活动库/媒体标记要保护，也没有 db 要归位、不需要 backup
    // 旁路 —— 这是「来回切目录」最常见也最理想的情况（上次迁移已把内容搬走）。
    // 一次 `rename(from → to)` 就能完成，不能再退回逐条目（155 条 ≈ 100 s+）。
    //
    // 两个平台差异必须在这里兜住：
    // - Android/Linux 的 `rename(2)` 允许把目录改名到**已存在的空目录**，而
    //   Windows 的 `MoveFileEx` 不允许（errno 183）。所以先删掉这个已经确认
    //   为空的目录；
    // - `to/download.db` 可能被活动库持有（即使目录看起来空，`init()` 也可能
    //   建过 db），必须先 `dispose()` 再动目录，成功/失败都要把库开回来。
    //
    // rename 的原子性保证源要么完整保留、要么已经整体到达 `to`。失败回退逐
    // 条目之前必须把空目标目录建回来（逐条目路径默认它存在）。
    if (shouldStop?.call() ?? false) {
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameAbort('stop_requested');
      return null;
    }
    // rename 前的源侧测量：主判据是"搬完再量一次目标、与搬之前比"。
    // `rename` 的返回值**只能当提示**（引擎契约），rename 在极端情况下
    // （FUSE/截断的上级挂载）可能返回成功而内容并未完整抵达。量不到源就
    // 干脆不走快路径 —— 此处零副作用，退回逐条目仍是安全的。
    final _DirSummary sourceMeasure;
    try {
      sourceMeasure = await _summarizeDirectory(sourcePath);
    } catch (_) {
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameAbort('source_measure_failed');
      return null;
    }
    downloadRenameDiagnostics.recordWholeDirectoryRenameAttempt();
    onProgress?.call(DownloadMigrationProgress(
      completed: 0,
      total: _summaryContentFiles(sourceMeasure),
      currentEntry: '整目录移动…',
      phase: DownloadMigrationPhase.moving,
    ));
    activeLifecycle.dispose();
    try {
      // 目标已确认为空：删掉它不会丢数据，却能让 Windows 也走一次 rename。
      // 注入点放在删除之后，覆盖真实失败现场（目标已删、rename 才失败）。
      await Directory(targetPath).delete();
      final injected = debugWholeRenameStepFails?.call('source_to_target');
      if (injected != null && injected.isNotEmpty) {
        throw FileSystemException(injected, sourcePath);
      }
      await retryWindowsRename(() => Directory(sourcePath).rename(targetPath));
      // 注入点放在 try 内：它模拟"rename 返回成功但内容不对"，不能走 catch。
      await debugWholeRenameAfterCoreRename?.call('after_core_rename');
    } catch (_) {
      // rename 失败：源仍在。先把空目标建回来，再重开活动库，最后回退逐条目。
      try {
        await Directory(targetPath).create(recursive: true);
      } catch (_) {}
      try {
        await activeLifecycle.init();
      } catch (_) {}
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameAbort('rename_failed_empty_target');
      LogManager.addLog(
        LogLevel.warning,
        'DownloadMigration',
        '整目录迁移：空目标 rename 失败，已重开活动库并回退逐条目',
      );
      return null;
    }
    // rename 返回成功还不算数：**先复核再切**。
    final verified = await _verifyWholeRenameTarget(
      targetPath: targetPath,
      expected: sourceMeasure,
    );
    if (verified != null) {
      // 目标内容与源对不上：把目标改回源名（数据回原位），重建空目标，
      // 重开源库，退回逐条目。此时 settings[22] 从未被改动。
      try {
        await retryWindowsRename(
            () => Directory(targetPath).rename(sourcePath));
      } catch (_) {
        // 连回滚都失败：目标内容仍在 to，但 settings 指向 from —— 绝不能
        // init()，否则会在空的 from 上建空库，把 to 里的真库孤儿化。
        downloadRenameDiagnostics
            .recordWholeDirectoryRenameFailure('rollback_failed');
        throw DownloadMigrationException(
          '整目录移动后内容核对不一致（$verified），且无法把目录退回 $sourcePath；'
          '数据仍完整保留在 $targetPath，请手工移回后再使用下载目录。',
        );
      }
      try {
        await Directory(targetPath).create(recursive: true);
      } catch (_) {}
      try {
        await activeLifecycle.init();
      } catch (_) {}
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameFailure('byte_mismatch');
      LogManager.addLog(
        LogLevel.warning,
        'DownloadMigration',
        '整目录迁移：空目标 rename 后核对不一致（$verified），'
            '已把内容退回源目录并回退逐条目',
      );
      return null;
    }
    // 复核通过：**立刻**把 settings[22] 写到 to，再 init()。
    //
    // 顺序不可反：源目录已经被 rename 走，settings 若还指向 from，
    // `init()` 的 `_getPath()` 会在不存在的 from 上重建空目录、`_initDb()`
    // 建空库 —— 这正是"下载全没了"的事故形态。与「搬完才切」不冲突：
    // 整目录 rename 完成的这一刻就是"搬完"。
    final published = await _publishWholeRenameRoot(
      writeRoot: () => activeWriter(targetPath),
    );
    if (published != null) {
      try {
        await retryWindowsRename(
            () => Directory(targetPath).rename(sourcePath));
      } catch (_) {
        downloadRenameDiagnostics
            .recordWholeDirectoryRenameFailure('rollback_failed');
        throw DownloadMigrationException(
          '内容已整目录移动到 $targetPath，但下载目录设置写入失败（$published），'
          '且目录无法退回 $sourcePath。数据完整在 $targetPath，'
          '请重启应用后手工选择该目录。',
        );
      }
      try {
        await Directory(targetPath).create(recursive: true);
      } catch (_) {}
      try {
        await activeLifecycle.init();
      } catch (_) {}
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameFailure('settings_write_failed');
      throw DownloadMigrationException(
        '整目录移动后无法写入下载目录设置（$published），已把内容退回 $sourcePath。',
      );
    }
    // settings[22] 已是 to，现在才开库。init() 失败只影响本进程的活动库句柄，
    // 不影响数据完整性（设置与内容都已在 to），仍报成功。
    try {
      await activeLifecycle.init();
    } catch (_) {
      LogManager.addLog(
        LogLevel.warning,
        'DownloadMigration',
        '整目录迁移：内容已就位，但活动库重开失败（空目标快路径）',
      );
    }
    downloadRenameDiagnostics.recordWholeDirectoryRenameSuccess();
    onProgress?.call(DownloadMigrationProgress(
      // 整目录 rename 搬的是目录里的文件；根级迁移自身文件（`download.db*` /
      // `.nomedia`）不算进度 —— 与逐条目路径的 `total` 同一口径。
      completed: _summaryContentFiles(sourceMeasure),
      total: _summaryContentFiles(sourceMeasure),
      currentEntry: '整目录移动完成',
      phase: DownloadMigrationPhase.moving,
      processedBytes: 0,
      totalBytes: 0,
    ));
    return DownloadMigrationResult(
      movedEntries: entries.length,
      skippedEntries: 0,
      failures: const <String>[],
      stopped: false,
      failedNames: const <String>[],
      cleanupPendingNames: const <String>[],
      allowCopyFallback: true,
      spaceReason: 'not_applicable',
      emptyShellDetected: false,
    );
  }
  // journal/WAL 的判定必须在条目白名单之前：它们本来就不在白名单里，
  // 先跑白名单只会被笼统判成 `target_not_empty`，丢掉「有未提交事务」这个
  // 关键诊断（也更容易让人误以为只是多了一个文件）。
  for (final suffix in <String>['-journal', '-wal', '-shm']) {
    try {
      if (await File('$targetPath/$kDownloadDatabaseFileName$suffix')
          .exists()) {
        downloadRenameDiagnostics
            .recordWholeDirectoryRenameAbort('journal_present');
        return null;
      }
    } catch (_) {
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameAbort('journal_present');
      return null;
    }
  }
  for (final entity in targetEntries) {
    if (!_isWholeRenameTargetEntry(p.basename(entity.path))) {
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameAbort('target_not_empty');
      return null;
    }
  }

  // §5.1-12：陈旧备份会让第 2 步撞 ENOTEMPTY，导致快路径**永久失效**。
  // 能还原就还原；目标已经存在时把陈旧备份改名留档（不删、不覆盖），
  // 释放 canonical 名字。
  if (await _directoryExistsSafe(backupPath)) {
    if (!await _directoryExistsSafe(targetPath)) {
      final restored = await _restoreWholeRenameTarget(backupPath, targetPath);
      if (!restored) {
        downloadRenameDiagnostics
            .recordWholeDirectoryRenameAbort('backup_present');
        return null;
      }
    } else {
      try {
        final stalePath = _uniqueSiblingBackupPath(backupPath);
        await Directory(backupPath).rename(stalePath);
        LogManager.addLog(
          LogLevel.warning,
          'DownloadMigration',
          '整目录迁移：发现陈旧备份，已改名留档 ${p.basename(stalePath)}',
        );
      } catch (_) {
        downloadRenameDiagnostics
            .recordWholeDirectoryRenameAbort('backup_present');
        return null;
      }
    }
  }

  // §5.1-9：停止请求只在**确认真的能走整目录**时才看一次。
  //
  // 不能放在前置条件最前面：`shouldStop` 在既有测试里是「第 N 次检查就停」
  // 的计数器（`_scanAndOrderBySizeDescending` 的注释写了同一条铁律）。提前多调一次会把
  // 回退路径的停止点提前到第 0 个条目，等于改变既有语义。
  if (shouldStop?.call() ?? false) {
    downloadRenameDiagnostics.recordWholeDirectoryRenameAbort('stop_requested');
    return null;
  }

  // rename 前的源侧测量（见空目标分支同一段注释）：主判据是"搬完再量一次
  // 目标、与搬之前比"。量不到源就不走快路径 —— 此刻零副作用。
  final _DirSummary sourceMeasure;
  try {
    sourceMeasure = await _summarizeDirectory(sourcePath);
  } catch (_) {
    downloadRenameDiagnostics
        .recordWholeDirectoryRenameAbort('source_measure_failed');
    return null;
  }
  downloadRenameDiagnostics.recordWholeDirectoryRenameAttempt();
  // 窗口前最后一帧进度：整目录是一次调用，用户至少能看到 total 与完成态。
  // total 用源侧测量到的文件数（`_summarizeDirectory` 本来就要为核对跑一次）。
  onProgress?.call(DownloadMigrationProgress(
    completed: 0,
    total: _summaryContentFiles(sourceMeasure),
    currentEntry: '整目录移动…',
    phase: DownloadMigrationPhase.moving,
  ));
  // 窗口开始（§5.2-1）：先关活动库，之后到第 6 步完成前不得再碰 DB。
  activeLifecycle.dispose();
  // 085 B5 复查：关库后立刻置位，覆盖「写 marker」的 await 窗口。
  // 窗口内别的入口 init 时，自愈读点必须返回 in_progress，不能把进行中的
  // marker 当崩溃现场（step=2 的恢复会把 backup 改名回 to，直接毁掉第 3 步）。
  _wholeRenameInFlight = true;
  // 窗口内的失败只在窗口外统一告警（§11.1：2–6 步禁止日志落盘）。
  String? deferredWarning;
  try {
    // §5.2-1b：marker 必须在第 2 步之前落盘，且 step 随进度前移。
    final markerWritten =
        await _writeWholeRenameMarker(DownloadWholeRenameMarker(
      from: sourcePath,
      to: targetPath,
      backup: backupPath,
      step: 2,
    ));
    if (!markerWritten) {
      await _clearWholeRenameMarker();
      try {
        await activeLifecycle.init();
      } catch (_) {}
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameFailure('marker_write_failed');
      LogManager.addLog(LogLevel.warning, 'DownloadMigration',
          '整目录迁移：崩溃 marker 写入失败，放弃快路径（已重开活动库）');
      return null;
    }
    await debugWholeRenameStepPause?.call('marker_written');

    // §5.2-2：目标旁路。
    try {
      final injected = debugWholeRenameStepFails?.call('target_to_backup');
      if (injected != null && injected.isNotEmpty) {
        throw FileSystemException(injected, targetPath);
      }
      await Directory(targetPath).rename(backupPath);
    } catch (_) {
      await _clearWholeRenameMarker();
      try {
        await activeLifecycle.init();
      } catch (_) {}
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameFailure('backup_rename_failed');
      LogManager.addLog(
          LogLevel.warning, 'DownloadMigration', '整目录迁移：目标旁路失败，已重开活动库并回退逐条目');
      return null;
    }

    // §5.2-3：核心 rename（一次 O(n) 的目录改名）。
    await _writeWholeRenameMarker(DownloadWholeRenameMarker(
      from: sourcePath,
      to: targetPath,
      backup: backupPath,
      step: 3,
    ));
    try {
      final injected = debugWholeRenameStepFails?.call('source_to_target');
      if (injected != null && injected.isNotEmpty) {
        throw FileSystemException(injected, sourcePath);
      }
      await Directory(sourcePath).rename(targetPath);
      // 注入点放在 try 内：它模拟"rename 返回成功但内容不对"，不能走 catch。
      await debugWholeRenameAfterCoreRename?.call('after_core_rename');
    } catch (_) {
      final restored = await _restoreWholeRenameTarget(backupPath, targetPath);
      if (!restored) {
        // 目标还原不了（`to` 已存在 / rename 抛错）。此时 settings[22] 仍指向
        // `to`，**绝不能直接 init()**：生产 `DownloadManager._getPath()` 会在
        // 不存在的 to 上建目录，`_initDb()` 建空库，把备份里的真库记录全部孤儿化。
        // 与第 4 步回滚同序：先把 settings 写回 from → init 打开源库 → 抛异常。
        var settingsWritten = false;
        try {
          await activeWriter(sourcePath);
          settingsWritten = true;
        } catch (_) {}
        if (settingsWritten) {
          try {
            await activeLifecycle.init();
          } catch (_) {}
        }
        downloadRenameDiagnostics.recordWholeDirectoryRenameFailure(
            settingsWritten ? 'rollback_failed' : 'settings_write_failed');
        if (!settingsWritten) {
          // 双失败：**不能** init —— settings 仍指向 to，init 会在 to 上建空库。
          // 保留 backup + marker，让下次启动的自愈读点重试写回。
          throw DownloadMigrationException(
            '整目录移动失败且目标无法还原，下载目录设置也没能写回 $sourcePath；'
            '备份保留在 $backupPath。重启应用后会自动重试。',
          );
        }
        LogManager.addLog(
          LogLevel.warning,
          'DownloadMigration',
          '整目录迁移：核心 rename 失败且目标无法还原；'
              '已写回旧目录并重新打开源库，备份与 marker 保留',
        );
        throw DownloadMigrationException(
          '整目录移动失败且目标无法还原；已把下载目录写回 $sourcePath 并打开旧库。'
          '备份保留在 $backupPath，请检查后再迁移。',
        );
      }
      await _clearWholeRenameMarker();
      try {
        await activeLifecycle.init();
      } catch (_) {}
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameFailure('rename_failed');
      LogManager.addLog(LogLevel.warning, 'DownloadMigration',
          '整目录迁移：核心 rename 失败，目标已还原、活动库已重开，回退逐条目');
      return null;
    }

    // §5.2-3b（新增）：**先复核再切**。rename 的返回值只能当提示 —— 引擎契约
    // 写得很清楚，前两版就是"rename 返回成功就直接改 settings"，然后在目标根
    // 建出空库。这里在动库（第 4 步）之前用一次独立测量给"搬完了"一个判据：
    // 文件数 + 总字节都必须与 rename 前量到的源一致，否则视为没搬完。
    //
    // 这一刻 `to` 里装的正好是源目录的全部内容（第 2 步已经把原目标挪到
    // backup），所以比对是严格的等值，不是"至少"。
    final verified = await _verifyWholeRenameTarget(
      targetPath: targetPath,
      expected: sourceMeasure,
    );
    if (verified != null) {
      // 回滚顺序与下面第 4 步失败完全一致：先把 to 整体改回 from（数据回原位），
      // 再把 backup 改回 to（恢复迁移前的目标现场），然后才谈库。
      var restoredSource = true;
      try {
        await Directory(targetPath).rename(sourcePath);
      } catch (_) {
        restoredSource = false;
      }
      if (!restoredSource) {
        // **保留 marker**：内容在 to、settings 仍在 from，重启后只能靠自愈去
        // 判断该往哪边恢复。清掉它等于把这次半状态从记录里抹掉。
        downloadRenameDiagnostics
            .recordWholeDirectoryRenameFailure('rollback_failed');
        throw DownloadMigrationException(
          '整目录移动后内容核对不一致（$verified），且无法把目录退回 $sourcePath；'
          '数据仍完整保留在 $targetPath（迁移前的目标在 $backupPath）。'
          '请手工恢复后再使用下载目录。',
        );
      }
      await _restoreWholeRenameTarget(backupPath, targetPath);
      await _clearWholeRenameMarker();
      // settings[22] 仍是 from，源目录也回来了 —— 这里 init() 打开的就是源库，
      // 不会在任何空目录上建库。
      try {
        await activeLifecycle.init();
      } catch (_) {}
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameFailure('byte_mismatch');
      LogManager.addLog(
        LogLevel.warning,
        'DownloadMigration',
        '整目录迁移：rename 后核对不一致（$verified），'
            '已把内容退回源目录、目标恢复原样，回退逐条目',
      );
      return null;
    }

    // §5.2-4：活动库归位。088 复查 P0-1 纠正为「谁大留谁」：
    // - 第 3 步 rename 把**源库本体**带进了 to；seed 副本可能更旧，也可能
    //   因为迁移窗口内的目标根写入而更大；
    // - 目标行数 >= 备份行数（或备份不可读）⇒ 保留目标、备份改名留档；
    // - 备份有记录且更大 ⇒ 目标改名 `.bak-*`、备份上位；
    // - 两边都不可用 ⇒ 保留现状，由出口 gate 报 `missing`/`unreadable`，
    //   不再把整目录误退回（否则会掩盖真正的库状态）。
    await _writeWholeRenameMarker(DownloadWholeRenameMarker(
      from: sourcePath,
      to: targetPath,
      backup: backupPath,
      step: 4,
    ));
    final backupDbPath = p.join(backupPath, kDownloadDatabaseFileName);
    final targetDbPath = p.join(targetPath, kDownloadDatabaseFileName);
    try {
      final targetRows = await downloadDatabaseRowCount(targetPath);
      final backupRows = await downloadDatabaseRowCount(backupPath);
      final keepTarget = targetRows != null &&
          targetRows > 0 &&
          (backupRows == null || targetRows >= backupRows);
      final promoteBackup = !keepTarget && backupRows != null && backupRows > 0;
      final targetDb = File(targetDbPath);
      final backupDb = File(backupDbPath);
      if (promoteBackup) {
        // seed 副本更大：旧目标库留档，副本上位。
        if (await targetDb.exists()) {
          await targetDb.rename(_uniqueMigrationBackupPath(targetDbPath));
        }
        await backupDb.rename(targetDbPath);
      } else {
        // 目标优先（或两边都不可用）：seed 副本改名留档（稍后挪回新根，
        // 成为 .bak-*）。此处不再因为"目标库不可用"抛异常：合法 0 行库/
        // 损坏库由 gate 统一判定，避免把已搬完的目录整体退回。
        if (await backupDb.exists()) {
          await backupDb.rename(_uniqueMigrationBackupPath(backupDbPath));
        }
      }
    } catch (_) {
      // §5.3 第 4 步：**先**整体 rename 回 from，**再**写 settings，**再** init。
      // 顺序反了 init() 会在已经被搬走的 to 上新建空目录 + 空库。
      try {
        await Directory(targetPath).rename(sourcePath);
      } catch (_) {
        try {
          await activeLifecycle.init();
        } catch (_) {}
        downloadRenameDiagnostics
            .recordWholeDirectoryRenameFailure('rollback_failed');
        throw DownloadMigrationException(
          '活动库未归位且内容无法退回旧目录；备份保留在 $backupPath，'
          '请手工恢复后再使用下载目录。',
        );
      }
      var settingsWritten = false;
      try {
        await activeWriter(sourcePath);
        settingsWritten = true;
      } catch (_) {}
      if (!settingsWritten) {
        // 双失败：内容已安全退回 from，但 settings 没写回。此时**不能 init**
        // ——配置若仍指向 to，`init()` 会在不存在的 to 上建空目录 + 空库。
        // 保留 marker，让下次启动的自愈读点重试写回。
        downloadRenameDiagnostics
            .recordWholeDirectoryRenameFailure('settings_write_failed');
        throw DownloadMigrationException(
          '活动库未归位，内容已退回旧目录 $sourcePath，但下载目录设置写回失败；'
          '备份在 $backupPath。重启应用后会自动重试。',
        );
      }
      await _clearWholeRenameMarker();
      try {
        await activeLifecycle.init();
      } catch (_) {}
      downloadRenameDiagnostics.recordWholeDirectoryRenameFailure('db_missing');
      throw DownloadMigrationException(
        '活动库未归位，已把内容退回旧目录 $sourcePath，'
        '备份在 $backupPath。',
      );
    }

    // 备份目录里可能还有更早的 `download.db.bak-*`（085 B7）：挪回新根，
    // 不要跟着旁路目录一起删掉。
    await _relocateDatabaseBackupsFromRenameBackup(
      to: targetPath,
      backup: backupPath,
    );

    // §5.2-5：`.nomedia` 归位。禁止新建/删除标记，只搬备份里已有的。
    await _writeWholeRenameMarker(DownloadWholeRenameMarker(
      from: sourcePath,
      to: targetPath,
      backup: backupPath,
      step: 5,
    ));
    try {
      final backupNoMedia = File(p.join(backupPath, kNoMediaFileName));
      final targetNoMedia = File(p.join(targetPath, kNoMediaFileName));
      if (await backupNoMedia.exists() && !await targetNoMedia.exists()) {
        await backupNoMedia.rename(targetNoMedia.path);
      }
    } catch (_) {
      deferredWarning = '整目录迁移：.nomedia 归位失败（内容已就位，只影响相册可见性）';
    }

    // marker 在重开库**之前**清：第 6 步的 init() 自己也会跑自愈读点，
    // 留着 step=5 会让它误以为崩溃、把刚搬过来的库再挪一遍。
    await _clearWholeRenameMarker();

    // §5.2-6a（新增）：**在这里**把 settings[22] 写到 to，再 init()。
    //
    // 为什么必须是本函数写、而不是等调用方（设置页 `_commitDownloadMigrationRoot`
    // / 任务壳续跑）在迁移返回后写：源目录此刻已经被 rename 走了。settings 若
    // 仍指向 from，下一步 `init()` 会在**不存在的 from** 上重建空目录 + 空库，
    // 记录全部孤儿化 —— 这就是事故形态。整目录 rename 完成的这一刻就是"搬完"，
    // 与用户规则「搬完才切」完全一致。
    //
    // 调用方在迁移返回时看到 settings[22] 已经等于 to，会走幂等分支跳过
    //（设置页 `_commitDownloadMigrationRoot` 的 `configured == normalizedTo`、
    // 任务壳 `resume` 的 `_sameDownloadRoot`），不会重复写或报错。
    final published = await _publishWholeRenameRoot(
      writeRoot: () => activeWriter(targetPath),
    );
    if (published != null) {
      // 写设置失败：内容已在 to，但 settings 指向 from。必须先整体退回，
      // 否则 init() 会在空的 from 上建库。退不回去就抛异常、绝不 init。
      try {
        await Directory(targetPath).rename(sourcePath);
      } catch (_) {
        downloadRenameDiagnostics
            .recordWholeDirectoryRenameFailure('rollback_failed');
        throw DownloadMigrationException(
          '内容已整目录移动到 $targetPath，但下载目录设置写入失败（$published），'
          '且目录无法退回 $sourcePath。数据完整在 $targetPath'
          '（迁移前的目标在 $backupPath），请重启应用后手工选择该目录。',
        );
      }
      await _restoreWholeRenameTarget(backupPath, targetPath);
      try {
        await activeLifecycle.init();
      } catch (_) {}
      downloadRenameDiagnostics
          .recordWholeDirectoryRenameFailure('settings_write_failed');
      throw DownloadMigrationException(
        '整目录移动后无法写入下载目录设置（$published），'
        '已把内容退回 $sourcePath 并恢复目标原样。',
      );
    }

    // §5.2-6：重开活动库（此时 settings[22] 已是 to）。
    var initFailed = false;
    try {
      await activeLifecycle.init();
    } catch (_) {
      initFailed = true;
    }
    // §5.2-7：清理备份；失败只告警（下次入口自愈会处理）。
    try {
      await Directory(backupPath).delete(recursive: true);
    } catch (_) {
      deferredWarning ??= '整目录迁移：备份清理失败，保留 ${p.basename(backupPath)}';
    }
    if (initFailed) {
      deferredWarning = '整目录迁移：内容已就位，但活动库重开失败';
    }
    if (deferredWarning != null) {
      LogManager.addLog(LogLevel.warning, 'DownloadMigration', deferredWarning);
    }

    downloadRenameDiagnostics.recordWholeDirectoryRenameSuccess();
    onProgress?.call(DownloadMigrationProgress(
      // 整目录 rename 搬的是目录里的文件；根级迁移自身文件（`download.db*` /
      // `.nomedia`）不算进度 —— 与逐条目路径的 `total` 同一口径。
      completed: _summaryContentFiles(sourceMeasure),
      total: _summaryContentFiles(sourceMeasure),
      currentEntry: '整目录移动完成',
      phase: DownloadMigrationPhase.moving,
      processedBytes: 0,
      totalBytes: 0,
    ));
    return DownloadMigrationResult(
      movedEntries: entries.length,
      skippedEntries: 0,
      failures: const <String>[],
      stopped: false,
      // 085 B5 复查：整目录路径没有任何 spaceCheck（rename 不需要复制兜底）。
      // 显式标成 not_applicable，避免默认值 `ok` 和入口日志互相矛盾。
      allowCopyFallback: true,
      spaceReason: 'not_applicable',
    );
  } finally {
    // 第 6 步与**所有**回滚/异常路径统一在这里收口：窗口结束，下一次 init
    // 的自愈读点恢复正常语义。marker 是否保留由各路径自己决定。
    _wholeRenameInFlight = false;
  }
}

/// rename 之后复核目标内容，返回 `null` = 一致；非 null = 不一致的原因。
///
/// 判据是**独立于 rename 的一次重新测量**（[measureDirectory]）：文件数与总
/// 字节都必须与 rename 前量到的源完全相同。只看"rename 没抛异常"是不够的 ——
/// 引擎契约里写明了 rename 的返回值只能当提示，数据没到位却在目标根 `init()`
/// 就是"下载全没了"的事故。
///
/// 量不出来（目标消失、权限、目录里有链接）同样算不一致：宁可退回慢路径，
/// 也不要在没核过的目录上切 settings。代价是一次递归 stat（21k 文件约 6.4 s），
/// 相对逐条目 322 s 可以忽略。
Future<String?> _verifyWholeRenameTarget({
  required String targetPath,
  required _DirSummary expected,
}) async {
  try {
    final actual = await migration_engine.measureDirectory(targetPath);
    if (actual.files != expected.files || actual.bytes != expected.bytes) {
      return '文件数 ${actual.files}/${expected.files}，'
          '字节 ${actual.bytes}/${expected.bytes}';
    }
    return null;
  } catch (e) {
    return '目标无法测量（${_describe(e)}）';
  }
}

/// 复核通过后把 `settings[22]` 写到新根；返回 `null` = 成功，非 null = 原因。
///
/// **只写设置，不 init**：调用点自己决定接下来怎么开库（成功路径紧跟第 6 步
/// 的 `init()`，失败路径先回滚目录再 `init()`）。把 init 塞进来会让
/// 「写失败 → 回滚」的顺序无法保证。
///
/// 写通道缺失（`debugDownloadMigrationWriteDownloadRoot == null`）按失败处理：
/// 生产由 `DownloadManager` 构造时注册，为 null 说明初始化顺序异常，此时更
/// 不能假定"反正下次启动会读到 to"。
Future<String?> _publishWholeRenameRoot({
  required Future<void> Function() writeRoot,
}) async {
  try {
    await writeRoot();
    return null;
  } catch (e) {
    return _describe(e);
  }
}

/// 终局库闸门（088 步骤 3）：所有成功出口都必须经过这里。
///
/// [sourceRows] 是迁移**开始前**从 `from/download.db` 读到的行数（调用方只读
/// 一次并传进来，避免迁移中途源库被外部改写）。判定：
/// - `null` / `0` → [DownloadDatabaseStatus.notApplicable]（没有记录要保护）；
/// - 目标库不存在 → `missing`；目标行数 < 源行数 → `behind`；
/// - 目标库损坏/打不开 → `unreadable`；否则 `ok`。
///
/// 非 `ok` / `notApplicable` 时写 `LogLevel.error`，并把一条人类可读失败追加到
/// `failures`。**绝不删除源库**：库没到位时源库是唯一的恢复依据。
///
/// 088 复查 P2-2：库状态只走 `databaseStatus` / `databasePending`，**不再**把
/// `download.db` 塞进 `failedNames`。否则 controller 会把它持久化成
/// `failedEntries`，下次续跑的 `retryEntries` 非空，整目录快路径会被
/// `abort('retry_pending')` 永久挡掉，只能退回几百秒的逐条目慢路径。
///
/// 092 步骤 2：计时归入 `db` 段（seed + gate 合计）。`db` 还包含 controller
/// 在 runner 之前做的那次 seed —— 两半共用同一个计数器，因为日志里"库相关
/// 开销"作为一个整体才有意义（拆开会让读者以为 seed 没算）。
Future<DownloadMigrationResult> _finishMigrationResult({
  required String from,
  required String to,
  required int? sourceRows,
  required DownloadMigrationResult result,
  bool sourceUnreadable = false,
}) async {
  final gated = await _timedBy(
    downloadMigrationTimingProbe.recordDb,
    () => _finishMigrationResultUnmeasured(
      from: from,
      to: to,
      sourceRows: sourceRows,
      result: result,
      sourceUnreadable: sourceUnreadable,
    ),
  );
  return _annotateRetainedSourceDatabase(from: from, to: to, result: gated);
}

/// 把「源根 `download.db` 仍留在旧目录」这一事实写进结果，并在内容已搬完时
/// 补一条 warning。
///
/// **只加提示，不动 `databaseSettled`**：源库留在旧根是 copy 模式的设计
/// （条目列表排除它、清理阶段也不删它，T9），把它当失败会让
/// `DownloadMigrationController` 的 `sourceSettled` 永远为假
/// （`download_migration_controller.dart:918` 要求"源目录空 + 无失败 + 库到位"），
/// `settings[22]` 就永远切不过去 —— 内容全搬完、配置却指着空的旧根，比不提示更糟。
///
/// 有失败 / 被停止时不打这条 warning：那时 UI 走的是"转移未完成"弹窗，再叠一条
/// 只会让日志更难读。
Future<DownloadMigrationResult> _annotateRetainedSourceDatabase({
  required String from,
  required String to,
  required DownloadMigrationResult result,
}) async {
  final retention = await downloadSourceDatabaseRetention(from);
  if (!retention.retained) {
    return result;
  }
  final annotated = result.copyWith(
    sourceDatabaseRetained: true,
    sourceDatabaseRows: retention.rows,
  );
  if (result.failures.isEmpty && !result.stopped) {
    LogManager.addLog(
      LogLevel.warning,
      'DownloadMigration',
      '旧目录仍保留 download.db（源 ${retention.rows ?? '未知'} 行）：'
          'copy 模式不搬也不删源库，旧目录里是迁移前的记录副本；'
          '删除旧目录前请先确认新目录的下载列表完整'
          '（toRoot=${_logRootLabel(to)}）',
    );
  }
  return annotated;
}

Future<DownloadMigrationResult> _finishMigrationResultUnmeasured({
  required String from,
  required String to,
  required int? sourceRows,
  required DownloadMigrationResult result,
  bool sourceUnreadable = false,
}) async {
  if (result.databaseStatus != DownloadDatabaseStatus.notChecked) {
    return result;
  }
  // 088 复查 P1-1：源库损坏/打不开时，`downloadDatabaseRowCount` 返回 null。
  // 把它当成 `notApplicable` 会让一次"源库读不出来"的迁移以成功销账。
  // 这里必须显式判 `unreadable`，保留 pending，等待人工恢复源库。
  if (sourceUnreadable) {
    LogManager.addLog(
      LogLevel.error,
      'DownloadMigration',
      '库未到位：fromRoot=${_logRootLabel(from)} toRoot=${_logRootLabel(to)} '
          'sourceRows=null targetRows=null '
          'databaseStatus=${DownloadDatabaseStatus.unreadable.name}',
    );
    return result.copyWith(
      databaseStatus: DownloadDatabaseStatus.unreadable,
      failures: <String>[...result.failures, '库未到位：源库无法读取（损坏或打不开）'],
    );
  }
  if (sourceRows == null || sourceRows == 0) {
    return result.copyWith(
        databaseStatus: DownloadDatabaseStatus.notApplicable);
  }

  DownloadDatabaseStatus status;
  int? targetRows;
  try {
    final probe = await _probeDownloadDatabase(to);
    targetRows = probe.rows;
    status = switch (probe.kind) {
      _DownloadDatabaseProbeKind.missing => DownloadDatabaseStatus.missing,
      _DownloadDatabaseProbeKind.unreadable =>
        DownloadDatabaseStatus.unreadable,
      _DownloadDatabaseProbeKind.readable => (probe.rows ?? 0) < sourceRows
          ? DownloadDatabaseStatus.behind
          : DownloadDatabaseStatus.ok,
    };
  } catch (_) {
    status = DownloadDatabaseStatus.unreadable;
  }

  if (status == DownloadDatabaseStatus.ok) {
    return result.copyWith(databaseStatus: status);
  }

  LogManager.addLog(
    LogLevel.error,
    'DownloadMigration',
    '库未到位：fromRoot=${_logRootLabel(from)} toRoot=${_logRootLabel(to)} '
        'sourceRows=$sourceRows '
        'targetRows=${targetRows ?? 'null'} databaseStatus=${status.name}',
  );
  final targetLabel =
      status == DownloadDatabaseStatus.unreadable ? '未知' : '${targetRows ?? 0}';
  final failure = '库未到位：目标 $targetLabel 行 / 源 $sourceRows 行';
  return result.copyWith(
    databaseStatus: status,
    failures: <String>[...result.failures, failure],
  );
}

/// 把 [from] 中**除 `download.db` 以外**的条目搬到 [to]。
///
/// 两种模式，由 [deleteSourceAsWeGo] 决定：
///
/// - **false（默认，稳妥）**：先把全部条目**复制**到新目录，旧目录一个都不删；
///   只有全部复制成功，才回头清理旧目录。代价是峰值占用约为两倍。
/// - **true（存储紧张）**：搬一本删一本（同文件系统内直接 rename），
///   峰值占用只比原来多一本；代价是源目录在过程中逐步消失。
///
/// 两种模式都可随时重入，这是"继续迁移"的基础：目标已存在同名条目且**内容
/// 匹配**的直接跳过（`_entityMatches`：类型 + 文件数 + 总字节）。
///
/// [onProgress] 每条目回调一次；[shouldStop] 返回 true 时在条目边界停下，
/// 已完成的成果全部保留。
///
/// ## [retryEntries] / [cleanupEntries]（078 §P0-1）
///
/// 两者都只是 **basename 集合**，不存绝对路径：
/// - [retryEntries]：上次失败的条目名。**只决定复制顺序**（失败项先处理），
///   不排除其它条目 —— 只按失败集合过滤会漏掉"上次已复制、源还在"的条目，
///   默认模式清理阶段就不会删它们，留下永久双份。
/// - [cleanupEntries]：上次已复制/已跳过、但因失败或中断尚未清理的条目名。
///   它们**不再复制**，但清理前必须再做一次 `_entityMatches` 安全复核：
///   目标可能被用户或外部改过，不匹配就记失败并保留源（`needsRecheck`）。
///   只在 `deleteSourceAsWeGo == false` 时生效；低存储模式按原语义重搬。
///
/// ## [prescan]（一次 stat 喂两处）
///
/// 非 null 时**不再自己列举、也不自己扫描**：条目清单、`totalBytes`、逐文件
/// `sizes` 与快路径清单全部来自这份 [scanDownloadMigrationSource] 的产物。
/// 调用方（`DownloadMigrationController.start`）先只读预扫一次，让 copy 模式的
/// 空间闸门吃同一份字节 —— 旧顺序里闸门自己重扫一遍源树，那趟既不在 `scan=`
/// 计时里，也与这里的预扫完全重复。
///
/// - **只服务 copy 模式**：`deleteSourceAsWeGo == true` 时忽略本参数（整目录
///   rename 必须排在任何扫描之前，见下方注释），预扫白付但不影响语义；
/// - 计划**不完整**（超 8 s 预算 / 条目读失败）时照旧消费：`totalBytesKnown`
///   为 false ⇒ 闸门自己重扫、快路径自己扫，与"引擎自己的预扫被打断"一致；
/// - 计划里的条目清单是**调用方那一刻**的源树快照，比引擎自己列举略早（中间
///   只隔 seed / `ensureRoot` / `applyRoot` 这几个必须排在闸门之后的动作）。
Future<DownloadMigrationResult> migrateDownloadEntries({
  required String from,
  required String to,
  bool deleteSourceAsWeGo = false,
  void Function(DownloadMigrationProgress progress)? onProgress,
  bool Function()? shouldStop,
  Set<String>? retryEntries,
  Set<String>? cleanupEntries,
  DownloadMigrationScanPlan? prescan,
}) async {
  final sourcePath = _normalize(from);
  final targetPath = _normalize(to);
  if (sourcePath.isEmpty || targetPath.isEmpty) {
    throw const DownloadMigrationException('源目录或目标目录为空');
  }
  // 预扫计划只服务 copy 模式：move 模式的整目录 rename 必须排在**任何扫描
  // 之前**（见下方"整目录快路径必须插在预扫之前"），提前扫一遍等于白付
  // 6–19 s。controller 也只在 copy 模式预扫，这里是防御直接调用方。
  final usablePrescan = deleteSourceAsWeGo ? null : prescan;
  // 098：静默进度实验。**只影响最外层回调**（见开关文档）：下游拿到的
  // `onProgress` 为 null，但 `_copyThenCleanUp` 会凭同一个开关保留字节进度
  // 管线与分块复制路径，所以复制实现不变。
  final silentProgress = effectiveMigrationSilentProgress() == 1;
  // 080 P1：每次迁移重置诊断，并**先记模式**再谈 errno。
  //
  // 默认模式（`deleteSourceAsWeGo == false`）走 `_copyThenCleanUp`，全程
  // `_copyEntity`、一次 rename 都不调 —— "同盘仍复制"是设计，不是 rename 失败。
  // 只有低存储模式才走 `_moveEntryByEntry` → `_moveEntity` 的 rename。
  downloadRenameDiagnostics
    ..reset()
    ..mode = deleteSourceAsWeGo ? 'move' : 'copy';
  if (sourcePath == targetPath) {
    return const DownloadMigrationResult(
      movedEntries: 0,
      skippedEntries: 0,
      failures: <String>[],
      stopped: false,
      databaseStatus: DownloadDatabaseStatus.notApplicable,
    );
  }
  if (_isInside(sourcePath, targetPath)) {
    // 源在目标内部：搬完还要清理源目录，而源本身就是目标的一部分
    // ⇒ 会把目标也清掉，必须拒绝。
    throw const DownloadMigrationException('源目录不能位于目标目录内部');
  }

  final source = Directory(sourcePath);
  if (!await source.exists()) {
    // 088 复查 P0-2：源目录不存在**不等于**迁移成功。旧实现直接返回
    // `notApplicable`（无 failures），controller 会据此清 pending —— 而目标
    // 可能根本没有库，于是"目录已搬走、记录仍缺失"被永久销账。
    // 只有目标库确实可用（存在且有记录）才允许 `notApplicable`。
    final targetProbe = await _probeDownloadDatabase(targetPath);
    if (targetProbe.kind == _DownloadDatabaseProbeKind.readable &&
        (targetProbe.rows ?? 0) > 0) {
      return const DownloadMigrationResult(
        movedEntries: 0,
        skippedEntries: 0,
        failures: <String>[],
        stopped: false,
        databaseStatus: DownloadDatabaseStatus.notApplicable,
      );
    }
    final status = targetProbe.kind == _DownloadDatabaseProbeKind.unreadable
        ? DownloadDatabaseStatus.unreadable
        : DownloadDatabaseStatus.missing;
    final targetLabel = status == DownloadDatabaseStatus.unreadable
        ? '未知'
        : '${targetProbe.rows ?? 0}';
    LogManager.addLog(
      LogLevel.error,
      'DownloadMigration',
      '库未到位：fromRoot=${_logRootLabel(sourcePath)} '
          'toRoot=${_logRootLabel(targetPath)} sourceRows=null '
          'targetRows=${targetProbe.rows ?? 'null'} databaseStatus=${status.name}',
    );
    return DownloadMigrationResult(
      movedEntries: 0,
      skippedEntries: 0,
      failures: <String>['库未到位：目标 $targetLabel 行 / 源目录不存在'],
      stopped: false,
      databaseStatus: status,
    );
  }
  // 088 步骤 3：**迁移开始前**只读一次源库行数。整目录路径会把源库 rename
  // 带走，逐条目路径不会删源库 —— 但统一在入口读一次，语义最简单，也不会
  // 被迁移中途的外部写入影响。
  //
  // 088 复查 P1-1：必须用内部 probe 区分 `missing` 与 `unreadable`。公开的
  // `downloadDatabaseRowCount` 把两者都压成 null；若直接用，源库损坏会在
  // gate 里被误判成 `notApplicable` 并销账。
  final sourceProbe = await _probeDownloadDatabase(sourcePath);
  final sourceRows = sourceProbe.kind == _DownloadDatabaseProbeKind.readable
      ? sourceProbe.rows
      : null;
  final sourceUnreadable =
      sourceProbe.kind == _DownloadDatabaseProbeKind.unreadable;
  // 082 P0：move 模式的「rename 失败后要不要回退复制」预检只在 move 模式算。
  //
  // - 整目录 rename 不需要空间：先算会让成功的快路径白付一次递归扫描；
  // - copy 模式全程 `_copyEntity`、一次 rename 都不调，`allowCopyFallback`
  //   根本没有消费方 —— 那条预检在这里是空转。
  //
  // copy 模式**另有**一条空间闸门（`checkCopyMigrationSpace`），判的是"目标卷
  // 放不放得下整份副本"，位置在下方 copy 分支（预扫之后、写目标之前）。
  //
  // 为什么不在 controller / typedef 上加参数（085 C1）：那会改掉
  // `DownloadMigrationRunner` 的签名，16 处测试闭包全部编译失败。
  // `from`/`to` 本来就在手里，入口算最省事。
  // MF-1：**建目标目录 + 清暂存残留是两个写动作**（`_cleanupPartialArtifacts`
  // 会 `delete(recursive: true)`）。两者都只能在空间闸门**之后**做，否则
  // "预检拒绝"时目标已经被建出来、残留已经被删掉，`errorMessage` 里
  // "源与目标都保持原样"就是假话。
  //
  // move 模式不需要空间闸门（整目录 rename / 逐条目 move 都不吃额外空间），
  // 且整目录快路径要用到这里建出来的目标目录，所以就地保留。
  // copy 在下方闸门通过后再做同样两步。
  if (deleteSourceAsWeGo) {
    final target = Directory(targetPath);
    if (!await target.exists()) {
      await target.create(recursive: true);
    }
    // 上次中断可能留下不完整的暂存条目，先清掉，免得后续判断被它干扰。
    await _cleanupPartialArtifacts(targetPath);
  }

  // 092 步骤 2：`scan` 段的头一半 —— 条目列举（含过滤）本身也是磁盘 IO，
  // 496 条目在小目录上可以忽略，真机上目标在源内部时这一层还要逐条判路径。
  //
  // 有预扫计划时这一步已经由 [scanDownloadMigrationSource] 做过（同一套过滤
  // 口径，且同样排在"任何写目标"之前），清单直接复用 —— 整条链路只对源树
  // 列一次、stat 一次。
  final List<FileSystemEntity> entries;
  final List<FileSystemEntity> ordered;
  if (usablePrescan != null) {
    entries = usablePrescan.orderedEntries;
    ordered = entries;
  } else {
    final listWatch = Stopwatch()..start();
    try {
      entries = await _listMigrationEntries(
        sourcePath: sourcePath,
        targetPath: targetPath,
      );
    } catch (e) {
      throw DownloadMigrationException('无法读取源目录：${_describe(e)}');
    }
    // 失败列表照样计：列举失败也已经付了时间，归因不该因为抛异常就缺一项。
    downloadMigrationTimingProbe.recordScan(listWatch.elapsed);
    // 失败项优先：只改顺序，不排除任何条目（见函数文档）。
    ordered = _stablePriorityOrder(entries, retryEntries);
  }

  // 081 P0 / 085 B6：整目录快路径必须插在**预扫之前**。
  //
  // 顺序理由：整目录成功时是一次 O(n) 的 `Directory.rename`（470 目录实测
  // 18594 ms），而全量扫描实测约 6.4 s。先扫再搬会白付 18.6 + 6.4 ≈ 25 s，
  // 正好贴死「< 25 s」的验收线。整目录快路径只用到 `entries` 的**长度**，
  // 不消费顺序，所以先传稳定优先序即可；扫描与 LPT 排序只在回退逐条目时做。
  if (deleteSourceAsWeGo) {
    final wholeRenameResult = await _tryWholeDirectoryRename(
      sourcePath: sourcePath,
      targetPath: targetPath,
      entries: ordered,
      deleteSourceAsWeGo: deleteSourceAsWeGo,
      retryEntries: retryEntries,
      cleanupEntries: cleanupEntries,
      shouldStop: shouldStop,
      onProgress: silentProgress ? null : onProgress,
    );
    if (wholeRenameResult != null) {
      // 085 B5 复查：整目录路径没有 spaceCheck（rename 不复制），入口日志
      // 必须与结果里的 `spaceReason` 一致，不能默认成 `copyFallback=allowed/ok`。
      LogManager.addLog(
        LogLevel.info,
        'DownloadMigration',
        '迁移前空间预检：copyFallback=not_applicable（整目录 rename 不需要复制兜底）',
      );
      return _finishMigrationResult(
        from: sourcePath,
        to: targetPath,
        sourceRows: sourceRows,
        sourceUnreadable: sourceUnreadable,
        result: wholeRenameResult,
      );
    }
  }

  // 只有 move 模式的逐条目路径会 `_moveEntity` → rename 失败后复制；copy 模式
  // 不调用 rename，`allowCopyFallback` 与「复制兜底」提示都没有意义，直接标
  // not_applicable。
  //
  // copy 模式另有一条**空间预检**（见下方 `checkCopyMigrationSpace`）：判的不是
  // "要不要回退复制"，而是"目标卷放不放得下整份副本"。它必须等预扫拿到字节后
  // 才能算，所以不在这个分支里。
  DownloadMigrationSpaceCheck? spaceCheck;
  if (deleteSourceAsWeGo) {
    spaceCheck =
        await checkDownloadMigrationSpace(from: sourcePath, to: targetPath);
    LogManager.addLog(
        LogLevel.info, 'DownloadMigration', '迁移前空间预检：${spaceCheck.toLogLine}');
  } else {
    LogManager.addLog(
      LogLevel.info,
      'DownloadMigration',
      '迁移前空间预检：copyFallback=not_applicable（copy 模式不调用 rename）',
    );
  }

  // 104 · LPT 调度 + **总量的唯一真相源**。
  //
  // 只在需要逐条目搬时执行：整目录 rename 已在上方提前返回，所以成功路径
  // 不付这次扫描。逐条目路径则用同一次 `scanEntryForCopy` 同时得到：
  // - LPT 排序所需的条目字节数；
  // - `totalBytes`（sizes 汇总，与复制写出的字节同源）；
  // - 复制阶段直接复用的逐文件 sizes（不再对同一棵树做第二次 stat）。
  //
  // 为什么不再读 `download.db.size`：它是 MiB 估算值（且可能滞后/偏大），
  // 与磁盘 stat 口径不同，曾造成「总量 1.8 GB / 实际 1.4 GB」。
  //
  // 预扫必须在**任何删除之前**执行：低存储模式边搬边删，删完再扫会算小。
  // 且不消费 `shouldStop`（那个回调在既有测试里是"第 N 次检查就停"的
  // 计数器，多调一次会把停止点提前到第 0 个条目）。预扫本身由
  // `debugDownloadMigrationScanBudget`（默认 8 秒）兜住，超预算时
  // `totalBytes == 0`（未知），绝不回落到库 `size` 伪装成精确值。
  //
  // 有预扫计划时**不再扫第二遍**：这份计划是 controller 在空间闸门之前就做好
  // 的，闸门与这里消费的是同一批 `statSync` 结果（见 [prescan] 的文档）。
  final DownloadMigrationScanPlan scanPlan;
  if (usablePrescan != null) {
    scanPlan = usablePrescan;
  } else {
    scanPlan = await _timedBy(
      downloadMigrationTimingProbe.recordScan,
      () => _scanAndOrderBySizeDescending(
        ordered,
        retryEntries,
        onScan: (scannedEntries) {
          if (!silentProgress && entries.isNotEmpty) {
            _emitScanProgress(
              sink: onProgress,
              scanned: scannedEntries,
            );
          }
        },
      ),
    );
  }
  // 预扫清单只知道字节，不知道"上次失败过"；第 N 次运行时把失败项提到最前。
  //
  // 与 `_scanAndOrderBySizeDescending` 里的比较器**等价**：那边是
  // `(isRetry desc, bytes desc, index asc)` 一次排完；这里是"先按
  // (bytes desc, index asc) 排"再做稳定分区 —— 两级都是稳定排序，结果逐项相同。
  final orderedLpt = usablePrescan == null
      ? scanPlan.orderedEntries
      : _stablePriorityOrder(scanPlan.orderedEntries, retryEntries);
  final totalBytes = scanPlan.totalBytes;

  if (deleteSourceAsWeGo) {
    final result = await _moveEntryByEntry(
      entries: orderedLpt,
      targetPath: targetPath,
      onProgress: silentProgress ? null : onProgress,
      shouldStop: shouldStop,
      totalBytes: totalBytes,
      scansByPath: scanPlan._scansByPath,
      allowCopyFallback: spaceCheck!.allowCopyFallback,
      spaceReason: spaceCheck.reason,
    );
    return _finishMigrationResult(
      from: sourcePath,
      to: targetPath,
      sourceRows: sourceRows,
      sourceUnreadable: sourceUnreadable,
      result: result,
    );
  }
  // copy 模式：**开始复制之前**确认目标卷放得下整份副本。
  //
  // 为什么放在这里：`required` 来自上面这趟预扫的真实字节和 —— 已经算过了，
  // 再遍历一遍是纯浪费（真机 30,731 文件一趟 traversal+stat ≈ 10 s）。
  // 为什么 move 模式不查：整根 rename 不吃额外空间，查了只会误拦。
  // 为什么抛异常而不是返回"失败结果"：返回结果会被下游当成"这一轮迁移结束"
  // 继续走库闸门、甚至写 `settings[22]` —— 而这里**一个文件都还没写**。
  // controller 对异常的处理是"保留 pending + 原样抛出"（不销账、不切根）。
  if (!deleteSourceAsWeGo) {
    final copySpace = await checkCopyMigrationSpace(
      from: sourcePath,
      to: targetPath,
      scannedBytes: scanPlan.totalBytesKnown ? totalBytes : null,
    );
    LogManager.addLog(LogLevel.info, 'DownloadMigration',
        '迁移前空间预检：copy 模式 ${copySpace.toLogLine}');
    if (!copySpace.allowed) {
      throw DownloadMigrationException(copySpace.errorMessage);
    }
    // MF-1：闸门通过之后才允许写目标 —— 建目录 + 清暂存残留。
    //
    // 顺序不能反：`_cleanupPartialArtifacts` 会删掉上次中断留下的
    // `.pk_partial_*` / `*.__picakeep_partial__`，那是**已经在做的事**，
    // 不能发生在"还没判定放不放得下"之前。
    final target = Directory(targetPath);
    if (!await target.exists()) {
      await target.create(recursive: true);
    }
    await _cleanupPartialArtifacts(targetPath);
  }
  final result = await _copyThenCleanUp(
    entries: orderedLpt,
    sourcePath: sourcePath,
    targetPath: targetPath,
    onProgress: silentProgress ? null : onProgress,
    shouldStop: shouldStop,
    cleanupEntries: cleanupEntries,
    totalBytes: totalBytes,
    scansByPath: scanPlan._scansByPath,
    fastCopyTree: scanPlan._fastCopyTree,
    // copy 模式不走 rename：没有"回退复制"这回事，如实标 not_applicable。
    allowCopyFallback: true,
    spaceReason: 'not_applicable',
  );
  return _finishMigrationResult(
    from: sourcePath,
    to: targetPath,
    sourceRows: sourceRows,
    sourceUnreadable: sourceUnreadable,
    result: result,
  );
}

/// 一次扫描的产物：条目总字节 + 每个文件的源大小（复制阶段直接复用）。
typedef _EntryScan = ({int bytes, Map<String, int> sizes});

/// 预扫结果 → 「条目路径 -> 文件数」。
///
/// 进度 `total` / `completed` 的唯一单位是**文件数**（与快路径
/// `FastCopyProgress.totalFiles` 同口径）。`sizes` 只收 `File`，目录不进表，
/// 所以 `sizes.length` 天然就是文件数 —— 不需要额外遍历或 stat。
Map<String, int> _fileCountsByPath(Map<String, _EntryScan> scansByPath) =>
    <String, int>{
      for (final scan in scansByPath.entries) scan.key: scan.value.sizes.length,
    };

/// Local fallback for tests that install IOOverrides.
///
/// Production cleanup uses MigrationFileCleanupWorker. IOOverrides are scoped
/// to the invoking isolate, so fake file systems stay on this local path.
Future<int> _deleteEntryWithFileProgress(
  FileSystemEntity entry, {
  required int expectedFileCount,
  required void Function() onFileDeleted,
}) async {
  if (entry is File) {
    if (expectedFileCount != 1) {
      throw FileSystemException('源文件数在复制校验后发生变化', entry.path);
    }
    await entry.delete();
    onFileDeleted();
    return 1;
  }
  if (entry is! Directory) {
    throw FileSystemException('不支持的源条目类型，无法清理', entry.path);
  }

  final descendants = await Directory(entry.path)
      .list(recursive: true, followLinks: false)
      .toList();
  final files = <File>[];
  final directories = <Directory>[Directory(entry.path)];
  for (final descendant in descendants) {
    if (descendant is File) {
      files.add(descendant);
    } else if (descendant is Directory) {
      directories.add(descendant);
    } else {
      throw FileSystemException('源目录包含无法安全清理的条目', descendant.path);
    }
  }
  if (files.length != expectedFileCount) {
    throw FileSystemException(
      '源文件数在复制校验后发生变化：'
      '预期 $expectedFileCount 个，当前 ${files.length} 个',
      entry.path,
    );
  }

  var nextFile = 0;
  Object? deleteError;
  StackTrace? deleteStack;
  Future<void> deleteWorker() async {
    while (deleteError == null && nextFile < files.length) {
      final file = files[nextFile++];
      try {
        await file.delete();
        onFileDeleted();
      } catch (error, stack) {
        deleteError ??= error;
        deleteStack ??= stack;
      }
    }
  }

  final workers = files.length < 4 ? files.length : 4;
  if (workers > 0) {
    await Future.wait(<Future<void>>[
      for (var i = 0; i < workers; i++) deleteWorker(),
    ]);
  }
  if (deleteError != null) {
    Error.throwWithStackTrace(deleteError!, deleteStack!);
  }

  directories.sort((a, b) => b.path.length.compareTo(a.path.length));
  for (final directory in directories) {
    await directory.delete();
  }
  return files.length;
}

/// 只数文件、不 stat：给「预扫没覆盖到」的条目补一个文件数。
///
/// 只在两种情形被调用：预扫被 8 秒预算截断 / 单条读失败（`fileCounts` 缺项），
/// 以及快路径自己扫树后进入清理阶段。生产常态走预扫缓存，不会走到这里。
Future<int> _countEntryFiles(FileSystemEntity entry) async {
  if (entry is File) return 1;
  if (entry is! Directory) return 0;
  if (isMigrationIoWorker || IOOverrides.current != null) {
    return _countEntryFilesHere(entry.path);
  }
  final path = entry.path;
  return runMigrationIo(() => _countEntryFilesHere(path));
}

Future<int> _countEntryFilesHere(String path) async {
  var files = 0;
  await for (final child
      in Directory(path).list(recursive: true, followLinks: false)) {
    if (child is File) files++;
  }
  return files;
}

/// 整目录 rename 的进度文件数：**排除根级迁移自身文件**（`download.db*` /
/// `.nomedia`），与逐条目路径的 `total` 保持同一口径。
///
/// 不排除的话，同一份 30 本漫画的库：整目录路径报 31（多算根级 `download.db`），
/// 逐条目路径报 30 —— 用户看到的「共 N 个文件」会随内部路径漂 1。
/// 内容核对（`_verifyWholeRenameTarget`）仍用完整文件数，**不要**拿这个函数
/// 替换 `expected.files`。
int _summaryContentFiles(_DirSummary summary) {
  var files = 0;
  for (final relative in summary.sizes.keys) {
    final atRoot = !relative.contains('/') && !relative.contains('\\');
    if (atRoot && isFastCopyMetaName(relative)) continue;
    files++;
  }
  return files;
}

/// 预扫产物：条目清单、真实总量、按条目路径缓存的逐文件 sizes。
///
/// 它是**只读**的（`list` + `statSync`），所以允许排在空间闸门之前 —— 这正是
/// 「一次 stat 喂两处」的前提：controller 先调 [scanDownloadMigrationSource]，
/// 闸门吃 [totalBytes]，复制引擎吃同一份 `sizes` / 快路径清单。
///
/// 字段含库内私有类型（`_EntryScan`），因此构造与读取都只在本库内发生：外部
/// 只读 [orderedEntries] / [totalBytes] / [totalBytesKnown]，再把对象原样传回
/// [migrateDownloadEntries] 的 `prescan`。
class DownloadMigrationScanPlan {
  const DownloadMigrationScanPlan._({
    required this.orderedEntries,
    required this.totalBytes,
    required this.totalBytesKnown,
    required this.scannedFiles,
    required Map<String, _EntryScan> scansByPath,
    FastCopyKnownTree? fastCopyTree,
  })  : _scansByPath = scansByPath,
        _fastCopyTree = fastCopyTree;

  /// 条目清单。**按字节降序（LPT）**；「失败项优先」由消费方按 `retryEntries`
  /// 再叠一层（见 [migrateDownloadEntries]）。
  final List<FileSystemEntity> orderedEntries;

  /// 所有条目都扫描成功时是真实磁盘字节总和；否则为 0（**未知**，不伪造）。
  final int totalBytes;

  /// [totalBytes] 是否可信：每个条目都扫过且没被预算打断。
  ///
  /// 为什么不能只看 `totalBytes > 0`：源确实为空时它也是 0。空间预检要区分
  /// "空源（不必预检）"与"预扫没跑完（字节未知）"，这两者对 copy 模式的结论
  /// 完全相反。
  final bool totalBytesKnown;

  /// Number of files whose metadata was actually read during this scan.
  /// This remains useful when the scan budget expires partway through an entry.
  final int scannedFiles;

  /// entry.path -> [scanEntryForCopy] 的结果。复制 worker 直接查表，零 stat。
  final Map<String, _EntryScan> _scansByPath;

  /// 同一趟预扫整理出的「绝对路径 + 大小」清单，交给文件级快路径复用
  /// （省掉它自己的目录遍历 + 第二遍 stat）。
  ///
  /// **只有全部条目都扫描成功时才非 null**：任何条目被预算打断或读失败时，
  /// 快路径必须自己重扫，才能复现改动前的报错 / 回退语义（链接、不可读目录
  /// 都在 `_scan` 里抛 `FileSystemException` 并让迁移回退条目级路径）。
  final FastCopyKnownTree? _fastCopyTree;
}

/// 只读预扫：列出待搬条目并逐文件 `statSync`，产出 [DownloadMigrationScanPlan]。
///
/// ## 为什么需要它
///
/// 旧顺序里同一棵源树被 stat 了两遍：controller 的空间闸门自己量一遍
/// （`checkCopyMigrationSpace(scannedBytes: null)` → `_measureSourceBytesForCopy`），
/// 引擎入口再预扫一遍。前一趟**不在 `scan=` 计时里**，日志上看不见；两趟各是
/// 「遍历 + 每文件一次 stat」，30,731 文件的库上是 5–11 s 量级。现在预扫提到
/// 闸门之前，闸门与复制引擎消费同一份结果。
///
/// ## 零副作用（T11）
///
/// 只 `list` + `statSync`：不建目录、不写文件、不删残留，因此可以排在"拒绝时
/// 目标里一个字节都不多出来"这条铁律**之前**。任何写目标的动作（`ensureRoot` /
/// seed / `applyRoot` / `target.create` / `_cleanupPartialArtifacts`）仍必须排在
/// 空间闸门之后 —— 本函数不改变那条顺序。
///
/// ## 失败语义
///
/// 返回 `null` = 连条目清单都没列出来（源不可读 / 路径非法）。调用方必须退回
/// 引擎自己的列举路径：那里会抛既有的 `无法读取源目录`，闸门也会按 "unknown"
/// 拒绝 —— 与改动前逐字一致。
///
/// 清单列出来了但**有条目读失败或被 8 s 预算打断**时仍返回计划，只是
/// [DownloadMigrationScanPlan.totalBytesKnown] 为 false：闸门据此自己重扫、
/// 快路径自己扫，与"引擎自己的预扫被打断"完全同一套退化路径。
Future<DownloadMigrationScanPlan?> scanDownloadMigrationSource({
  required String from,
  required String to,
  void Function(DownloadMigrationProgress progress)? onProgress,
}) async {
  final sourcePath = _normalize(from);
  final targetPath = _normalize(to);
  if (sourcePath.isEmpty || targetPath.isEmpty) {
    return null;
  }
  // 098 静默进度实验：与引擎自己的预扫同一口径（开关开着就一帧都不发）。
  final sink = effectiveMigrationSilentProgress() == 1 ? null : onProgress;
  final listWatch = Stopwatch()..start();
  final List<FileSystemEntity> entries;
  try {
    entries = await _listMigrationEntries(
      sourcePath: sourcePath,
      targetPath: targetPath,
    );
  } catch (_) {
    return null;
  }
  downloadMigrationTimingProbe.recordScan(listWatch.elapsed);
  if (entries.isNotEmpty) _emitScanProgress(sink: sink, scanned: 0);
  return _timedBy(
    downloadMigrationTimingProbe.recordScan,
    () => _scanAndOrderBySizeDescending(
      entries,
      null,
      onScan: (scannedFiles) {
        if (entries.isNotEmpty) {
          _emitScanProgress(sink: sink, scanned: scannedFiles);
        }
      },
    ),
  );
}

/// 扫描文件数进度帧的唯一构造函数。
///
/// 预扫现在有两个入口（controller 的 [scanDownloadMigrationSource]、引擎自己的
/// 回退预扫），帧文案必须逐字一致，否则同一段 UI 会随入口漂移。
void _emitScanProgress({
  required void Function(DownloadMigrationProgress progress)? sink,
  required int scanned,
}) {
  sink?.call(DownloadMigrationProgress(
    completed: scanned,
    // 扫描途中真实总文件数未知；108 个顶层条目不能冒充文件总数。
    total: 0,
    currentEntry: '正在扫描文件',
    phase: DownloadMigrationPhase.scanning,
    processedBytes: 0,
    totalBytes: 0,
  ));
}

/// 入口条目的列举 + 过滤：`download.db*` / `.nomedia` / 「通往目标的分支」不搬。
///
/// 抽出来是为了让 [scanDownloadMigrationSource] 与 [migrateDownloadEntries] 用
/// **同一套**过滤口径。两处各写一份的后果不是"多扫几项"，而是预扫字节与真正
/// 复制的字节口径分叉（空间闸门会按错的基数判）。
Future<List<FileSystemEntity>> _listMigrationEntries({
  required String sourcePath,
  required String targetPath,
}) async {
  return (await Directory(sourcePath).list(followLinks: false).toList())
      .where((e) => p.basename(e.path) != kDownloadDatabaseFileName)
      // 085 B7：`download.db.bak-*` 是库的自动备份，不是作品条目。
      // 不排除的话它会被当作品搬走，还会让整目录快路径的目标白名单失效。
      .where((e) => !_isDownloadDatabaseBackupName(p.basename(e.path)))
      // 080 复查 must-fix 4：`.nomedia` 是**扫描隔离标记**，不是作品条目。
      // 不排除的话：源根有它时 `movedEntries`/`total` 会 +1，用户会看到一个
      // 名叫 ".nomedia" 的"作品"；它还会被搬走、旧根失去标记。
      // 目标根的标记由 `DownloadMediaVisibility` 在迁移前后单独写。
      .where((e) => p.basename(e.path) != kNoMediaFileName)
      // **目标在源内部时必须跳过"通往目标的那条路径"。**
      //
      // 真机实证（用户配置）：旧目录 `/storage/emulated/0/1/pica`、
      // 新目录 `/storage/emulated/0/1/pica/picakeep/download` —— 目标就在源
      // 里面。此前这种情况直接抛「目标目录不能位于源目录内部」，
      // 于是"继续转移"每次必失败、续传状态永远清不掉（用户真机卡了好几天）。
      //
      // 正确做法不是拒绝，而是**别把目标自己当成一个待搬条目**：
      // 少了这一条过滤，`picakeep/` 会被整个搬进
      // `picakeep/download/`，形成自嵌套。
      .where((e) => !_isOnPathToTarget(e.path, targetPath))
      .toList();
}

/// 扫描每个条目、汇总总量，并按字节数降序做 LPT 排序（079 P0-7 / 104）。
///
/// ## 为什么只扫描一次
///
/// 旧实现有三套口径：LPT 用 `_entityBytes`、进度总量优先读 `download.db.size`
/// （MiB 估算，曾把 1.4 GB 实际数据报成 1.8 GB）、复制又用 `scanEntryForCopy`。
/// 现在统一为**同一次 `scanEntryForCopy`**：
/// - `totalBytes` 是 `sizes` 的汇总，与复制写入字节同源；
/// - `scansByPath` 直接交给复制 worker，同一棵树不再 stat 第二遍；
/// - 同一趟顺手把「绝对路径 + 大小 + 目录」整理成 [FastCopyKnownTree]，交给
///   **文件级快路径**复用（[FastCopyKnownTree] 的文档说明为什么需要它）；
/// - 库 `size` 列只保留给空间预检（安全预算），不再进入进度总量。
///
/// 返回 `totalBytes == 0` 表示未知（超预算 / 任一条目扫描失败），调用方
/// 必须让 UI 显示"统计中"，绝不能回落到估算值。
///
/// ## 预算
///
/// 刻意**不接受 `shouldStop`**：那个回调在既有测试里是"第 N 次检查就停"的
/// 计数器，预扫多消费一次会把停止点提前（详见 `migrateDownloadEntries`）。
/// 停止由 [debugDownloadMigrationScanBudget]（默认 8 秒）兜底；预算检查同时
/// 下沉到 [scanEntryForCopy] 的 `abort`，巨型目录不会把预扫拖成无界。
Future<DownloadMigrationScanPlan> _scanAndOrderBySizeDescending(
  List<FileSystemEntity> entries,
  Set<String>? retryEntries, {
  required void Function(int scannedFiles) onScan,
}) async {
  if (isMigrationIoWorker || IOOverrides.current != null) {
    return _scanAndOrderHere(entries, retryEntries, onScan: onScan);
  }
  final input = <(String, int)>[
    for (final entry in entries)
      (entry.path, entry is Directory ? 1 : (entry is File ? 0 : 2)),
  ];
  final events = ReceivePort();
  final subscription = events.listen((event) => onScan(event as int));
  try {
    final result = await _scanMigrationPlanInBackground(
      input,
      retryEntries,
      debugDownloadMigrationScanBudget,
      events.sendPort,
    );
    debugMigrationScanStatCalls += result.statCalls;
    return result.plan;
  } finally {
    await subscription.cancel();
    events.close();
  }
}

Future<({DownloadMigrationScanPlan plan, int statCalls})>
    _scanMigrationPlanInBackground(
  List<(String, int)> input,
  Set<String>? retryEntries,
  Duration budget,
  SendPort events,
) =>
        runMigrationIo(() async {
          debugDownloadMigrationScanBudget = budget;
          final entries = <FileSystemEntity>[
            for (final item in input)
              switch (item.$2) {
                1 => Directory(item.$1),
                0 => File(item.$1),
                _ => Link(item.$1),
              },
          ];
          final clock = Stopwatch()..start();
          var lastSent = -50;
          var scannedFiles = 0;
          final plan = await _scanAndOrderHere(
            entries,
            retryEntries,
            onScan: (count) {
              scannedFiles = count;
              if (clock.elapsedMilliseconds - lastSent >= 50) {
                lastSent = clock.elapsedMilliseconds;
                events.send(count);
              }
            },
          );
          events.send(scannedFiles);
          return (plan: plan, statCalls: debugMigrationScanStatCalls);
        });
Future<DownloadMigrationScanPlan> _scanAndOrderHere(
  List<FileSystemEntity> entries,
  Set<String>? retryEntries, {
  required void Function(int scannedFiles) onScan,
}) async {
  final watch = Stopwatch()..start();
  bool overBudget() => watch.elapsed > debugDownloadMigrationScanBudget;
  final scansByPath = <String, _EntryScan>{};
  // entry.path -> 该条目内部**相对条目根**的目录（含空目录），只用于给快路径
  // 重建目录树；没有它，复用清单会把空目录整个丢掉。
  final dirsByPath = <String, Set<String>>{};
  final sized = <({FileSystemEntity entry, int bytes, int index})>[];
  var totalBytes = 0;
  var scannedFiles = 0;
  var complete = true;

  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    var bytes = 0;
    if (!overBudget()) {
      debugMigrationScanStatCalls++; // 真实扫描的条目数（测试 seam）
      try {
        final entryDirs = <String>{};
        final scan = await scanEntryForCopy(
          entry,
          abort: overBudget,
          dirsOut: entryDirs,
          onFileScanned: () => onScan(++scannedFiles),
        );
        scansByPath[entry.path] = scan;
        if (entryDirs.isNotEmpty) dirsByPath[entry.path] = entryDirs;
        bytes = scan.bytes;
        totalBytes += bytes;
      } on _ByteScanAborted {
        // 目录内部超预算：整份总量按"未知"处理，已扫到的部分不冒充总量。
        complete = false;
      } on FileSystemException {
        // 单条读不到：让复制 worker 照常尝试并记录失败；总量保持未知。
        complete = false;
      }
    } else {
      complete = false;
    }
    sized.add((entry: entry, bytes: bytes, index: i));
  }

  final isRetry = <FileSystemEntity>{};
  if (retryEntries != null && retryEntries.isNotEmpty) {
    for (final entry in entries) {
      if (retryEntries.contains(p.basename(entry.path))) {
        isRetry.add(entry);
      }
    }
  }

  sized.sort((a, b) {
    final aRetry = isRetry.contains(a.entry);
    final bRetry = isRetry.contains(b.entry);
    // 失败重试永远在前。
    if (aRetry != bRetry) return aRetry ? -1 : 1;
    // 同优先级内按字节降序（LPT）。
    if (a.bytes != b.bytes) return b.bytes.compareTo(a.bytes);
    // 同大小保持原顺序（稳定）。
    return a.index.compareTo(b.index);
  });

  return DownloadMigrationScanPlan._(
    orderedEntries: <FileSystemEntity>[for (final s in sized) s.entry],
    totalBytes: complete ? totalBytes : 0,
    totalBytesKnown: complete,
    scannedFiles: scannedFiles,
    scansByPath: scansByPath,
    fastCopyTree:
        complete ? _buildFastCopyTree(entries, scansByPath, dirsByPath) : null,
  );
}

/// 把这一趟预扫的 per-entry 结果拼成快路径能直接用的「绝对路径」清单。
///
/// 为什么在入口拼、而不是让快路径拼：入口这边本来就有 `entry.path` 与
/// 「相对条目根」的键，拼出来就是快路径 `_scan` 会算出的同一组相对路径；
/// 过滤 / 排序 / 汇总仍由快路径的 `_composePlan` 统一做，两条来源同构。
///
/// 返回 `null` 表示清单不完整（防御：`complete` 为真时不应发生），调用方据此
/// 回退到快路径自己的 `_scan`。
FastCopyKnownTree? _buildFastCopyTree(
  List<FileSystemEntity> entries,
  Map<String, _EntryScan> scansByPath,
  Map<String, Set<String>> dirsByPath,
) {
  final fileSizes = <String, int>{};
  final directories = <String>[];
  for (final entry in entries) {
    final scan = scansByPath[entry.path];
    if (scan == null) return null;
    if (entry is Directory) {
      directories.add(entry.path);
      for (final rel in dirsByPath[entry.path] ?? const <String>{}) {
        directories.add(p.join(entry.path, rel));
      }
    }
    for (final item in scan.sizes.entries) {
      fileSizes[item.key.isEmpty ? entry.path : p.join(entry.path, item.key)] =
          item.value;
    }
  }
  return FastCopyKnownTree(fileSizes: fileSizes, directories: directories);
}

/// 目录字节统计被 [debugDownloadMigrationScanBudget] 中断的内部信号。
class _ByteScanAborted implements Exception {
  const _ByteScanAborted();
}

/// 失败项优先（`retryEntries` 里的条目排到最前），其余保持原顺序。
///
/// "稳定"指其余条目的相对顺序不变：进度条不会因为重排而抖动，
/// 也让测试能断言"只重试失败项"的顺序语义。
List<FileSystemEntity> _stablePriorityOrder(
  List<FileSystemEntity> entries,
  Set<String>? priority,
) {
  if (priority == null || priority.isEmpty || entries.length < 2) {
    return entries;
  }
  final first = <FileSystemEntity>[];
  final rest = <FileSystemEntity>[];
  for (final entry in entries) {
    (priority.contains(p.basename(entry.path)) ? first : rest).add(entry);
  }
  if (first.isEmpty) {
    return entries;
  }
  return <FileSystemEntity>[...first, ...rest];
}

/// 存储紧张模式：搬一本删一本。
///
/// 074 §4 P1-3：条目级并发 1–4（[_migrationConcurrency] 自适应）。
/// 早退语义：`shouldStop` 只让 worker 在**条目边界**停止，已在飞的条目先落地
/// （成功/失败都算）再统一返回 —— 不用 `Future.wait` 的 `eagerError`，
/// 否则在飞复制会被打断，留下半写 staging。
Future<DownloadMigrationResult> _moveEntryByEntry({
  required List<FileSystemEntity> entries,
  required String targetPath,
  void Function(DownloadMigrationProgress progress)? onProgress,
  bool Function()? shouldStop,
  int totalBytes = 0,
  Map<String, _EntryScan> scansByPath = const <String, _EntryScan>{},
  bool allowCopyFallback = true,
  String spaceReason = 'ok',
}) async {
  var moved = 0;
  var skipped = 0;
  final failures = <String>[];
  final failedNames = <String>[];
  var stopped = false;
  // 098：静默进度（只切断最外层回调；`keepChunkedCopy` 保证复制实现不变）。
  final silentProgress = effectiveMigrationSilentProgress() == 1;
  final progressSink = silentProgress ? null : onProgress;
  final keepChunkedCopy = onProgress != null || silentProgress;
  // 082 P3：检测到空壳后**整轮**停止。
  //
  // 不能用 `break`：`Future.wait` 起了 1–4 个 worker 共享 `next`，
  // `break` 只结束当前 worker，其余会把 entries 继续吃完、继续删源。
  var aborted = false;
  var next = 0;
  // 079 P0-7：任务级累计已处理字节。只在**同步段**累加（Dart 单 isolate，
  // `await` 之间无抢占），因此并发 1–4 下也单调不减。
  //
  // ⚠️ 复查 must-fix 2：**只报"已落地条目"的累计值**，绝不把在飞字节加进来。
  // 在飞帧报 `processedBytes + entryWritten` 会在 worker 交错时被另一个 worker
  // 的落地帧（只报 `processedBytes`）盖掉 —— 大文件在飞值 1MB、下一个落地帧
  // 回到 10 字节，就是实测到的"26 帧回退 3 次"。壳遇到回退会清空速度样本。
  // 在飞进度由 `currentEntryBytes/currentEntryTotalBytes` 表达，足够。
  var processedBytes = 0;
  // 进度单位与 `_copyThenCleanUp` 一致：**文件数**（预扫的 `sizes` 条数）。
  // 预扫缺失的条目在 worker 补扫后再补进 `totalFiles`。
  final fileCounts = _fileCountsByPath(scansByPath);
  var totalFiles = 0;
  for (final entry in entries) {
    totalFiles += fileCounts[entry.path] ?? 0;
  }
  var movedFiles = 0;

  Future<void> worker() async {
    while (true) {
      // 082 P3：`aborted` 必须在**循环顶部**统一判断，所有 worker 一起退出。
      if (aborted) return;
      if (stopped || (shouldStop?.call() ?? false)) {
        // 保持既有语义：用户停止要上报 `stopped=true`，不能被空壳中止的
        // `aborted` 分支顺手吞掉（085 C4）。
        stopped = true;
        return;
      }
      if (next >= entries.length) {
        return;
      }
      final entry = entries[next++];
      final name = p.basename(entry.path);
      final destinationPath = p.join(targetPath, name);
      var entryTotal = 0;
      // 078 §P0-2：目标"存在"不等于"已完成"。必须类型 + 文件数 + 总字节裁决；
      // 不匹配时**隔离**旧目标再重搬（不覆盖、不 merge），隔离失败记失败保源。
      var matchedFiles = 0;
      if (await _entityMatches(
        entry,
        destinationPath,
        onSourceFiles: (count) => matchedFiles = count,
      )) {
        // 续传时的主要路径：上次已经搬过去了。源里这份多余的副本也顺手清掉。
        skipped++;
        // 079 P0-7：跳过的条目**计入** processed（它们不会再搬一次）；
        // 不计会让 ETA 永远偏大。字节取预扫缓存，与 `totalBytes` 同源。
        processedBytes +=
            scansByPath[entry.path]?.bytes ?? await _entityBytes(entry);
        final known = fileCounts[entry.path];
        if (known == null) {
          fileCounts[entry.path] = matchedFiles;
          totalFiles += matchedFiles;
          movedFiles += matchedFiles;
        } else {
          movedFiles += known;
        }
        try {
          await entry.delete(recursive: true);
        } catch (e) {
          // 旧代码这里是 `catch (_) {}`：删不掉就静默留下双份，用户永远不知道。
          failures.add('$name: ${_describe(e)}');
          failedNames.add(name);
        }
      } else {
        try {
          // 复查 S4：低存储模式同样接受失败注入，否则"删源/搬移失败"只能靠
          // 平台相关的句柄技巧去构造（Windows 与 Linux 行为不同）。
          if (debugMigrationEntryFails?.call(name) ?? false) {
            throw FileSystemException('测试注入：搬移失败', entry.path);
          }
          if (await _exists(destinationPath)) {
            await _isolateConflict(destinationPath);
          }
          // 预扫缓存缺失时才补扫；`scanEntryForCopy` 与旧的 `_entityBytes`
          // 是同一趟遍历（list + 逐文件 stat），额外只为拿到文件数。
          final scan = scansByPath[entry.path] ??
              await _timedBy<_EntryScan>(
                downloadMigrationTimingProbe.recordEntryBytes,
                () => scanEntryForCopy(entry),
              );
          entryTotal = scan.bytes;
          if (fileCounts[entry.path] == null) {
            fileCounts[entry.path] = scan.sizes.length;
            totalFiles += scan.sizes.length;
          }
          await _moveEntity(entry, destinationPath,
              totalBytes: entryTotal,
              allowCopyFallback: allowCopyFallback,
              onBytes: keepChunkedCopy
                  ? (processed, total) {
                      // 完成值由下面的条目结束回调统一报，避免重复回调。
                      if (progressSink == null || processed >= total) return;
                      progressSink(
                        DownloadMigrationProgress(
                          completed: movedFiles,
                          total: totalFiles,
                          currentEntry: name,
                          phase: DownloadMigrationPhase.moving,
                          currentEntryBytes: processed,
                          currentEntryTotalBytes: total,
                          // 只报已落地字节（见上面的 ⚠️）。
                          processedBytes: processedBytes,
                          totalBytes: totalBytes,
                        ),
                      );
                    }
                  : null);
          processedBytes += entryTotal;
          movedFiles += scan.sizes.length;
          moved++;
        } on DownloadMigrationEmptyTargetException catch (e) {
          // 082 P3：源非空、目标 0 文件 ⇒ 立刻中止整轮。
          // 对外口径是「最多再丢当前并发批」；0 本由 P1 的删源前校验保证。
          failures.add('搬移校验失败：${e.name} 目标为空');
          failedNames.add(e.name);
          aborted = true;
          LogManager.addLog(
              LogLevel.warning,
              'DownloadMigration',
              '检测到空壳，已中止后续搬移：${e.name}'
                  '（源 ${e.sourceFiles} 文件 / 目标 0 文件）');
          // 走 while 顶部的统一退出，不能在这里 break（只停当前 worker）。
          continue;
        } catch (e) {
          // 单个条目失败不终止整批：把失败记下来继续搬其余的，
          // 用户之后可以再点一次"继续迁移"重试这些条目。
          // 079 P0-7：**失败的条目不计入** processed（下次还要重试）。
          failures.add('$name: ${_describe(e)}');
          failedNames.add(name);
        }
      }
      // 单 isolate 内 `movedFiles +=` 本就原子（两个 await 之间没有抢占点），
      // 不需要锁；`currentEntry` 允许乱序。
      progressSink?.call(
        DownloadMigrationProgress(
          completed: movedFiles,
          total: totalFiles,
          currentEntry: name,
          phase: DownloadMigrationPhase.moving,
          currentEntryBytes: entryTotal,
          currentEntryTotalBytes: entryTotal,
          processedBytes: processedBytes,
          totalBytes: totalBytes,
        ),
      );
    }
  }

  // 092 步骤 2：`copy` 段的计时边界 = worker 池的起止，**不在条目内部埋点**。
  //
  // 为什么按池计时而不是累加每条目：1–4 个 worker 并行，条目窗口互相重叠，
  // 每条目都 start/stop 要跨 `await` 保存一个实例，条数越多越容易漏；一条
  // `Future.wait` 只有一个同步出口，`finally` 收口就覆盖了正常结束和异常。
  // move 模式下删源也在 worker 里，所以这里的 copy 天然**包含**删源。
  final copyWatch = Stopwatch()..start();
  try {
    await Future.wait(<Future<void>>[
      for (var i = 0; i < _migrationConcurrency(entries.length); i++) worker(),
    ]);
  } finally {
    downloadMigrationTimingProbe.recordCopy(copyWatch.elapsed);
  }

  // 078 复查 S5：低存储模式**不产出** `cleanupPendingNames`。
  //
  // 旧实现在这里按"目标存在"反推一份待清理清单，但 controller 在低存储模式
  // 固定传 `cleanupEntries: null`（见 `DownloadMigrationController.start`），
  // 所以那份数据永远没人读 —— 是死数据，而且会误导后续维护者以为低存储模式
  // 也有"只清理"的续跑路径。语义定死：低存储模式按"搬一本删一本"整体重试，
  // 删源失败的条目仍进 `failedNames`，下次重新搬（此时目标已存在且匹配 →
  // skipped + 再删一次），不需要额外的待清理集合。
  return DownloadMigrationResult(
    movedEntries: moved,
    skippedEntries: skipped,
    failures: failures,
    stopped: stopped,
    failedNames: failedNames,
    allowCopyFallback: allowCopyFallback,
    spaceReason: spaceReason,
    emptyShellDetected: aborted,
  );
}

/// P12：本次是否允许走文件级快路径。
///
/// 只有在「全新迁移」才成立：目标根不存在，或只含 `.nomedia` / `download.db*`
/// 这类控制文件。真实 controller 会先 seed 库、先写 `.nomedia`，所以这里
/// 必须看 [isFastCopyTargetFresh] 的“无内容”语义，而不是字面空目录。
///
/// 以下 `debug*` 都是**测试注入的条目级语义**（verify / 分派计数 / 并发数）：
/// 它们一旦被设置，就回退旧路径，保证既有安全网单测仍测的是它声称的那条链。
Future<bool> _canUseFastCopy({
  required String targetPath,
  required Set<String>? cleanupEntries,
  required List<FileSystemEntity> entries,
}) async {
  if (entries.isEmpty) return false;
  if (cleanupEntries != null && cleanupEntries.isNotEmpty) return false;
  if (!debugFastCopyEnabled) return false;
  if (debugMigrationEntryFails != null ||
      debugMigrationAfterCopyPublish != null ||
      debugMigrationDirectorySummaryProbe != null ||
      debugMigrationFileSizeProbe != null) {
    return false;
  }
  if (debugMigrationConcurrencyOverride > 0) return false;
  if (effectiveMigrationConcurrencyOverride() > 0) return false;
  return isFastCopyTargetFresh(targetPath);
}

/// 默认模式：先全部复制（不删源），全部成功后才清理旧目录。
///
/// **只要复制阶段有任何失败或没做完，就一个源条目都不删** ——
/// 这是这个模式存在的意义：最坏情况只是"新目录多了一份副本"，
/// 而不是"旧的那份没了、新的那份还不全"。
///
/// 074 §4 P1-3：复制阶段条目级并发；`stopped` / 失败判定放在**所有在飞任务
/// 落地之后**（`Future.wait` 不带 `eagerError`），不允许打断在飞复制。
///
/// 078 §P0-1：返回值额外带上 `failedNames` / `cleanupPendingNames`，
/// 让 controller 能把"失败项"与"已复制未清理项"一起持久化。
///
/// 078 复查 S5：`cleanupPendingNames` **只在默认模式**有意义（低存储模式不产出，
/// controller 也不消费）。
Future<DownloadMigrationResult> _copyThenCleanUp({
  required List<FileSystemEntity> entries,
  required String sourcePath,
  required String targetPath,
  void Function(DownloadMigrationProgress progress)? onProgress,
  bool Function()? shouldStop,
  Set<String>? cleanupEntries,
  int totalBytes = 0,
  Map<String, _EntryScan> scansByPath = const <String, _EntryScan>{},
  FastCopyKnownTree? fastCopyTree,
  bool allowCopyFallback = true,
  String spaceReason = 'ok',
}) async {
  var copied = 0;
  var skipped = 0;
  final failures = <String>[];
  final failedNames = <String>[];
  var stopped = false;
  // 079 P0-7：任务级累计已处理字节（同步段累加，并发下单调不减）。
  var processedBytes = 0;
  // 进度 `total` / `completed` 的唯一单位是**文件数**（与快路径同口径）。
  //
  // 预扫对每个条目已经逐文件 stat 过一遍，`sizes` 的条数就是文件数（目录不
  // 进 `sizes`）；预扫缺失的条目在 worker 里补扫时再把数量补进 `totalFiles`。
  // 因此预扫被 8 秒预算截断时 `total` 是**下界**（只增不减），但最后一帧一定
  // 等于真实文件总数 —— 见 `test/download_directory_migration_test.dart` 里
  // 「total 是文件数不是条目数」这条契约。
  final fileCounts = _fileCountsByPath(scansByPath);
  var totalFiles = 0;
  for (final entry in entries) {
    totalFiles += fileCounts[entry.path] ?? 0;
  }
  var copiedFiles = 0;
  // 已经在新目录里就位的条目，复制阶段全部成功后回头清理这些源。
  final readyToClean = <FileSystemEntity>[];
  // 129 复查：原来这里有一个 `copiedSummaries`（复制期账本），verify 曾拿它当
  // 源侧快照以省一次源树遍历。现在 verify 必须独立重走源树（见 `_verifyCopied`），
  // 账本已无消费方 —— 留着只会诱使下一个人再把它传回 verify，故直接删掉。
  // 来自上次 pending 的"已复制未清理"条目：清理前必须复核目标，不匹配不删源。
  final needsRecheck = <String>{};
  // 078 复查 S2：`needsRecheck` 复核失败后**必须继续留在待清理集合里**。
  //
  // 只写 `failedNames` 会导致第三次运行时该条目既不在 `cleanupEntries` 里、
  // 又被当成"本次新条目"处理 —— 目标不匹配 → 隔离改名 + 重搬，把用户改过的
  // 内容挪进 `conflict_*`。语义定死：这类条目**保留待清理、不自动隔离**。
  final recheckPending = <String>[];
  var next = 0;
  // 098：静默进度（只切断最外层回调；`keepChunkedCopy` 保证复制实现不变）。
  final silentProgress = effectiveMigrationSilentProgress() == 1;
  final progressSink = silentProgress ? null : onProgress;
  final keepChunkedCopy = onProgress != null || silentProgress;

  // P12：只要目标是“全新”（不存在或只剩控制文件），整批文件不再按条目走
  // `_entityMatches` → staging → rename → verify，而是一次扫描摊平后由 4 个
  // worker 直接写最终名。失败/取消时 `readyToClean` 只含真正完整的条目，
  // 后续的早退分支不会删任何源。
  var fastCopyUsed = false;
  if (await _canUseFastCopy(
    targetPath: targetPath,
    cleanupEntries: cleanupEntries,
    entries: entries,
  )) {
    final watch = Stopwatch()..start();
    FastCopyResult? fastResult;
    try {
      fastResult = await runFastCopy(
        sourceRoot: sourcePath,
        targetRoot: targetPath,
        // 入口预扫这一趟**已经**遍历过源树并逐文件 stat 过；把清单交下去，
        // 快路径就不再自己扫第二遍（省一趟目录遍历 + 一遍 stat）。清单为
        // null（预扫超预算 / 任一条目读失败）时快路径自己扫，行为与改动前
        // 完全一致。`debugFastCopyIgnoreKnownTree` 只为单测的"旧行为"对照臂。
        knownTree: debugFastCopyIgnoreKnownTree ? null : fastCopyTree,
        shouldStop: shouldStop,
        onProgress: progressSink == null
            ? null
            : (progress) => progressSink(
                  DownloadMigrationProgress(
                    completed: progress.doneFiles,
                    total: progress.totalFiles,
                    currentEntry: progress.currentRel,
                    phase: DownloadMigrationPhase.copying,
                    currentEntryBytes: progress.currentFileBytes,
                    currentEntryTotalBytes: progress.currentFileTotalBytes,
                    // 完成帧的 doneBytes 已含当前文件；非最后一帧把它从
                    // processed 里扣掉，只让 currentEntryBytes 表示它，避免
                    // P8「剩余字节」提前归零。最后一帧保留旧语义
                    // （currentEntryBytes==currentEntryTotalBytes），随后清理
                    // 阶段会把两者对齐到 total。
                    processedBytes: progress.isFileComplete &&
                            progress.doneFiles < progress.totalFiles
                        ? progress.doneBytes - progress.currentFileBytes
                        : progress.doneBytes,
                    // 沿用预扫口径：预算被打断时保持“未知”，不拿快路径扫描
                    // 结果伪造一个旧契约里不存在的精确总量。
                    totalBytes: totalBytes,
                  ),
                ),
      );
    } on FileSystemException catch (e) {
      // 扫描/建目录失败发生在任何 cleanup 之前；回退条目级路径让它按条目
      // 继续隔离单点失败（例如某个不可读目录），不能把整批任务打死。
      LogManager.addLog(
        LogLevel.warning,
        'DownloadMigration',
        '快速复制准备失败，回退条目级路径：${e.message}',
      );
      fastResult = null;
    } finally {
      downloadMigrationTimingProbe.recordCopy(watch.elapsed);
    }
    final result = fastResult;
    if (result != null) {
      fastCopyUsed = true;
      downloadRenameDiagnostics
        ..fastCopyUsed = true
        ..fastCopyFiles = result.files
        ..fastCopyBytes = result.bytes
        ..fastCopyPlanReused = result.planReused
        ..fastCopyDirectorySpread = result.directoriesSpread;
      final completed = <FileSystemEntity>[];
      for (final entry in entries) {
        final name = p.basename(entry.path);
        if (!isFastCopyMetaName(name) &&
            result.completedEntries.contains(name)) {
          completed.add(entry);
        }
      }
      readyToClean.addAll(completed);
      copied = completed.length;
      processedBytes += result.bytes;
      failures.addAll(result.failures);
      failedNames.addAll(result.failedEntries);
      stopped = result.cancelled;
      if (!result.isSuccess && failures.isEmpty) {
        failures.add(
          '快速复制未完成：${result.files}/${result.totalFiles} 文件',
        );
      }
      LogManager.addLog(
        LogLevel.info,
        'DownloadMigration',
        '快速复制${result.isSuccess ? '完成' : '中止'}：'
            'files=${result.files}/${result.totalFiles} '
            'bytes=${result.bytes}/${result.totalBytes} '
            'cancelled=${result.cancelled} '
            'failures=${result.failures.length}',
      );
    }
  }

  Future<void> copyWorker() async {
    while (true) {
      if (stopped || (shouldStop?.call() ?? false)) {
        stopped = true;
        return;
      }
      if (next >= entries.length) {
        return;
      }
      final entry = entries[next++];
      final name = p.basename(entry.path);
      final destinationPath = p.join(targetPath, name);
      var entryTotal = 0;
      final recheck = cleanupEntries != null && cleanupEntries.contains(name);
      // 078 §P0-2：目标"存在"不等于"已完成"，按类型 + 文件数 + 总字节裁决。
      //
      // `onSourceFiles` 顺手把源条目的文件数带回来（判等内部本来就统计过），
      // 免掉为了进度口径再走一遍目录树。
      var matchedFiles = 0;
      if (await _timedBy(
        downloadMigrationTimingProbe.recordEntryMatch,
        () => _entityMatches(
          entry,
          destinationPath,
          onSourceFiles: (count) => matchedFiles = count,
        ),
      )) {
        skipped++;
        // 079 P0-7：跳过的条目计入 processed（不会重搬）；不计 ETA 会偏大。
        // 字节取预扫缓存，保证与 `totalBytes` 同一口径。
        processedBytes +=
            scansByPath[entry.path]?.bytes ?? await _entityBytes(entry);
        // 跳过的条目同样是"已完成"，按文件数计入进度（预扫缺失时用判等
        // 顺带量到的数）。
        final known = fileCounts[entry.path];
        if (known == null) {
          fileCounts[entry.path] = matchedFiles;
          totalFiles += matchedFiles;
          copiedFiles += matchedFiles;
        } else {
          copiedFiles += known;
        }
        readyToClean.add(entry);
        if (recheck) needsRecheck.add(name);
      } else if (recheck && await _exists(destinationPath)) {
        // 123：条件里必须额外判「目标真的存在」。
        //
        // 原条件只看 `recheck && !_entityMatches`，但 false 有两种原因：
        // **目标存在但不匹配** vs **目标根本不存在**。后者（上次复制失败或
        // 被清掉）被误判成"用户改过目标"⇒ 报错文案错（写着"目标已存在"），
        // 而且**永远不再复制**，每次重试都死在这里。
        // 真机实测：目标目录只有 1 个条目，却报了 95 项"目标已存在且内容不匹配"。
        // needsRecheck 语义：上次已复制过、本次目标却不匹配 ⇒ 目标可能被用户
        // 或外部改过。**不隔离、不复制**（隔离会把用户改过的内容改名，复制又
        // 会覆盖它），只记失败并保留源，让用户自己判断。
        //
        // 复查 S2：同时把它留在待清理集合里 —— 否则下一次运行它会被当成
        // "本次新条目"，走进"隔离 + 重搬"分支，用户改过的目标就被改名了。
        failures.add('$name: 目标已存在且内容不匹配，未覆盖也未删除源');
        failedNames.add(name);
        recheckPending.add(name);
      } else {
        try {
          if (debugMigrationEntryFails?.call(name) ?? false) {
            throw FileSystemException('测试注入：复制失败', entry.path);
          }
          if (await _exists(destinationPath)) {
            // 本次新处理的条目：隔离旧目标再重搬（与 M1 一致，禁止覆盖/merge）。
            await _isolateConflict(destinationPath);
          }
          // 126 / P8：预扫已经对每个条目做过 `scanEntryForCopy`，这里直接
          // 复用同一份 `sizes`。只有预扫超预算/单条失败（缓存缺失）时，
          // 才在这里补一次扫描；这时 `totalBytes` 本来就是 0（未知），
          // 不会出现"总量按库估算、复制按磁盘"的双口径。
          final _EntryScan scan = scansByPath[entry.path] ??
              await _timedBy<_EntryScan>(
                downloadMigrationTimingProbe.recordEntryBytes,
                () => scanEntryForCopy(entry),
              );
          entryTotal = scan.bytes;
          // 预扫缺失（预算截断 / 单条读失败）时，这里才第一次知道该条目的
          // 文件数：补进 `total`，进度文案的「共 N 个文件」才不会停在旧下界。
          if (fileCounts[entry.path] == null) {
            fileCounts[entry.path] = scan.sizes.length;
            totalFiles += scan.sizes.length;
          }
          // 079 P0-7 / 复查 must-fix 2：**只报已落地条目的累计值**，不把在飞
          // 字节加进来（在飞帧报大值、下一个落地帧回落，壳会判定"回退"并清空
          // 速度样本）。在飞进度由 `currentEntryBytes/TotalBytes` 表达。
          final copySummary = await _timedBy<_CopySummary>(
              downloadMigrationTimingProbe.recordEntryEntity,
              () => _copyEntity(entry, destinationPath,
                  totalBytes: entryTotal,
                  fileSizes: scan.sizes,
                  onBytes: keepChunkedCopy
                      ? (processed, total) {
                          // 完成值由条目结束回调统一报，避免重复回调。
                          if (progressSink == null || processed >= total) {
                            return;
                          }
                          progressSink(
                            DownloadMigrationProgress(
                              completed: copiedFiles,
                              total: totalFiles,
                              currentEntry: name,
                              phase: DownloadMigrationPhase.copying,
                              currentEntryBytes: processed,
                              currentEntryTotalBytes: total,
                              processedBytes: processedBytes,
                              totalBytes: totalBytes,
                            ),
                          );
                        }
                      : null));
          // 118 · 安全交叉校验（**零额外 IO**）。
          //
          // `copySummary` 记的是「这次实际写出去的文件数与字节数」，而
          // `scan` 来自复制前对**源树**的独立统计。两者必须相等 —— 不等就
          // 说明有文件被静默跳过/截断。
          //
          // 为什么必须有这一条：若复制本身漏了文件，`copySummary` 会跟着少算，
          // 目标侧与它仍然「相符」⇒ 校验通过 ⇒ **删源丢数据**。
          // 拿复制前的源树统计做一次等值比对，就补回了这个缺口，
          // 而 `entryTotal`/`scan.sizes` 是本来就要算的（进度条/复制用），
          // **不增加任何 IO**。
          //
          // 不能只比字节：目录里若漏掉一个 0 字节文件，字节总和不变，但文件数
          // 会少；只看字节会让这条交叉校验放行。
          //
          // 129 复查：还必须**逐文件**比。文件数相同、总字节相同时，一个文件
          // 短写 + 另一个变长会正好抵消；比对 `scan.sizes` 与 `copySummary.sizes`
          // 才能当场发现，而不是留给删源前的 verify。
          if (copySummary.files != scan.sizes.length ||
              (entryTotal > 0 && copySummary.bytes != entryTotal) ||
              !_sameFileSizes(scan.sizes, copySummary.sizes)) {
            throw DownloadMigrationException(
              '复制统计与源条目不符，源已保留：$name'
              '（写出 ${copySummary.files} 文件/${copySummary.bytes} 字节 / '
              '源树 ${scan.sizes.length} 文件/$entryTotal 字节）',
            );
          }
          processedBytes += entryTotal;
          copied++;
          copiedFiles += scan.sizes.length;
          readyToClean.add(entry);
        } catch (e) {
          // 079 P0-7：**失败的条目不计入** processed（下次还要重试）。
          failures.add('$name: ${_describe(e)}');
          failedNames.add(name);
        }
      }
      progressSink?.call(
        DownloadMigrationProgress(
          completed: copiedFiles,
          total: totalFiles,
          currentEntry: name,
          phase: DownloadMigrationPhase.copying,
          currentEntryBytes: entryTotal,
          currentEntryTotalBytes: entryTotal,
          processedBytes: processedBytes,
          totalBytes: totalBytes,
        ),
      );
    }
  }

  // 092 步骤 2：`copy` 段 = 复制 worker 池的起止（口径同 `_moveEntryByEntry`：
  // 并行窗口重叠，按池计时比逐条目累加稳，且只有一个出口要收口）。
  //
  // ⚠️ 这一段**包含** `verify`：每个条目开头的 `_entityMatches` 与清理前的
  // `_verifyCopied` 都在 worker 里。verify 段是子集，不从 copy 里扣。
  final copyWatch = Stopwatch()..start();
  try {
    if (fastCopyUsed) {
      // 文件已经由快路径写完后，不再启动条目级 copyWorker。
      await Future<void>.value();
    } else {
      await Future.wait(<Future<void>>[
        for (var i = 0; i < _migrationConcurrency(entries.length); i++)
          copyWorker(),
      ]);
    }
  } finally {
    downloadMigrationTimingProbe.recordCopy(copyWatch.elapsed);
  }

  // P12：删源前的最便宜防线——目标根若在复制后被外部删掉，绝不进入 cleanup。
  // 只 stat 目标根本身（1 次），不做 95 次条目级 verify；逐文件落盘已由
  // `copyFileTo` 的「写入量 + 实际长度」双判覆盖。
  if (fastCopyUsed && !await Directory(targetPath).exists()) {
    failures.add('快速复制后目标根不存在，源已保留');
  }

  if (stopped || failures.isNotEmpty) {
    // 没复制完或有失败：保留全部源文件，等用户重试。
    // 但 `readyToClean` 里那批"目标已完整、只差清理"的条目必须报出去，
    // 否则下次 pending 为空会整库重新扫描（078 §P0-1 R1）。
    //
    // 复查 S2：`recheckPending`（复核失败）也要一起报出去 —— 它们的源还在、
    // 目标被用户改过，必须继续占着"待清理"位置，否则下次会被隔离重搬。
    return DownloadMigrationResult(
      movedEntries: copied,
      skippedEntries: skipped,
      failures: failures,
      stopped: stopped,
      failedNames: failedNames,
      cleanupPendingNames: <String>[
        ...readyToClean.map((entry) => p.basename(entry.path)),
        ...recheckPending.where((name) =>
            !readyToClean.any((entry) => p.basename(entry.path) == name)),
      ],
      allowCopyFallback: allowCopyFallback,
      spaceReason: spaceReason,
    );
  }

  // 清理阶段同样按**文件数**：`total` = 待清理条目的文件数之和，`completed`
  // = 已删掉的文件数。成功路径上两者相等 ⇒ 最后一帧正好 100%。
  //
  // 文件数取 copy 段记下的 `fileCounts`。快路径在预扫被预算截断时会自己扫树，
  // 那种情形下条目还没进过账 —— 这里只数一遍文件（不 stat），把 `total` 补齐。
  var cleanupTotalFiles = 0;
  for (final entry in readyToClean) {
    var count = fileCounts[entry.path];
    if (count == null) {
      count = await _countEntryFiles(entry);
      fileCounts[entry.path] = count;
      totalFiles += count;
    }
    cleanupTotalFiles += count;
  }
  var cleanedFiles = 0;
  final cleanupProgressWatch = Stopwatch()..start();
  var lastCleanupProgressUs = -1;
  var lastCleanupProgressCount = -1;
  var nextClean = 0;
  final cleanupFailures = <String>[];
  final cleanupFailedNames = <String>[];
  final stillPending = <String>[];

  void reportCleanupProgress(String currentEntry, {bool force = false}) {
    final sink = progressSink;
    if (sink == null) return;
    if (cleanedFiles == lastCleanupProgressCount) return;
    final elapsedUs = cleanupProgressWatch.elapsedMicroseconds;
    if (!force &&
        lastCleanupProgressUs >= 0 &&
        elapsedUs - lastCleanupProgressUs <
            debugMigrationCleanupProgressInterval.inMicroseconds) {
      return;
    }
    lastCleanupProgressUs = elapsedUs;
    lastCleanupProgressCount = cleanedFiles;
    sink(
      DownloadMigrationProgress(
        completed: cleanedFiles,
        total: cleanupTotalFiles,
        currentEntry: currentEntry,
        phase: DownloadMigrationPhase.cleaningUp,
        processedBytes: processedBytes,
        totalBytes: totalBytes,
      ),
    );
  }

  Future<void> cleanWorker(MigrationFileCleanupWorker? cleanupWorker) async {
    while (true) {
      if (stopped || (shouldStop?.call() ?? false)) {
        stopped = true;
        return;
      }
      if (nextClean >= readyToClean.length) {
        return;
      }
      final entry = readyToClean[nextClean++];
      final name = p.basename(entry.path);
      final destinationPath = p.join(targetPath, name);
      // 082 P1：来自上次运行（cleanupEntries）的条目才允许写回 `stillPending`。
      //
      // 「本次新复制失败」若也写进去，下一轮会以 `recheck=true` 再跑：目标不匹配
      // ⇒ 既不再复制、也不删源，永久卡住（085 C3 的死锁）。
      final fromPreviousRun = needsRecheck.contains(name);
      try {
        // The copy-time manifest cannot authorize a later recursive delete:
        // sources can gain files and targets can disappear after a worker ends.
        // Every path uses the same final verification, running off the UI isolate.
        {
          // 082 P1（核心防线）：**所有**条目在删源前都复核「文件数 + 总字节」，
          // 不再只复核 needsRecheck。上次运行 / 本次复制都可能被外部改过，
          // 删源前不核对就是"日志说成功、文件却没了"的来源。
          //
          // 129 复查（must-fix 1）：这里**不再**把复制期的 `copySummary` 当源侧
          // 账本传给 verify。复制完成后源可能被外部改动（文件变大 / 新增文件），
          // 目标仍等于旧账本 ⇒ 判 ok ⇒ 删源 ⇒ 新增字节丢失。verify 必须独立
          // 重走源树，逐文件比。
          final check = await _verifyCopied(entry, destinationPath);
          if (!check.ok) {
            downloadRenameDiagnostics.recordCopyVerifyFailure();
            final emptyShell = check.sourceFiles > 0 && check.targetFiles == 0;
            if (emptyShell) {
              downloadRenameDiagnostics.recordEmptyTarget();
            }
            // 失败日志必须能直接定位「哪个条目、差多少」。只写"校验失败"会让
            // 用户/维护者无法区分少一个文件、文件被截短、还是目标整个丢了。
            final verifyReason = check.sourceFiles < 0 || check.targetFiles < 0
                ? '复制校验失败（源或目标读取失败），保留源'
                : '复制校验失败，保留源'
                    '（源 ${check.sourceFiles} 文件/${check.sourceBytes} 字节，'
                    '目标 ${check.targetFiles} 文件/${check.targetBytes} 字节）';
            cleanupFailures.add('$name: $verifyReason');
            cleanupFailedNames.add(name);
            if (fromPreviousRun) stillPending.add(name);
            // 085 C3：只有「本次新复制失败」才丢目标；来自上次运行的失败**不得**
            // 删目标（目标可能含用户改动，:824-829 的契约是不隔离用户改动）。
            if (!fromPreviousRun) {
              await _discardBadTarget(destinationPath);
            }
            continue;
          }
        }
        // Verification awaits background IO. Honor a stop received during that
        // await before starting the irreversible source cleanup.
        if (shouldStop?.call() ?? false) {
          stopped = true;
          if (!stillPending.contains(name)) stillPending.add(name);
          return;
        }
        // 124 · 测试开关：复制后**不删源**。
        //
        // `--dart-define=PICA_COPY_KEEP_SOURCE=1` 开启，默认关（生产行为不变）。
        // 用途：反复测复制速度时，避免删源把下一轮的前置状态打乱；
        // 也方便与 MT / TwinTrack 在同一份数据上反复对比。
        if (kCopyKeepSourceEnabled) {
          debugCopyKeepSourceSkippedDeletes++;
        } else if (cleanupWorker != null) {
          var reportedForEntry = 0;
          await cleanupWorker.delete(
            path: entry.path,
            isDirectory: entry is Directory,
            expectedFileCount: fileCounts[entry.path] ?? 0,
            onProgress: (deleted) {
              final delta = deleted - reportedForEntry;
              if (delta <= 0) return;
              reportedForEntry = deleted;
              cleanedFiles += delta;
              reportCleanupProgress(name);
            },
          );
        } else {
          await _deleteEntryWithFileProgress(
            entry,
            expectedFileCount: fileCounts[entry.path] ?? 0,
            onFileDeleted: () {
              cleanedFiles++;
              reportCleanupProgress(name);
            },
          );
        }
      } catch (e) {
        // 删不掉只是留下冗余副本，数据仍然安全。
        cleanupFailures.add('$name: ${_describe(e)}');
        cleanupFailedNames.add(name);
        // A partial per-file delete leaves the source shorter than the good
        // target. Keep recheck state so a retry cannot isolate that target.
        if (!stillPending.contains(name)) stillPending.add(name);
      }
      reportCleanupProgress(name, force: true);
    }
  }

  // 094 §3 补充风险：`fsync` 是 writeback 错误（ENOSPC / EIO）在删源前唯一能
  // 返回错误的地方，而长度校验只读 `i_size`（页缓存）。fsync=0 的构建（094 之后
  // 的默认）必须在**删源之前**把脏页推一次，否则可能"校验通过、删了源、目标其实
  // 没写进去"。fsync=1 时该函数立即返回、不产生任何系统调用；放在 cleanupWatch
  // 之外，避免把 sync 的耗时算进 cleanup 段。
  // Fast copy owns a separate kernel and does not flush per file, even when
  // the legacy-copy fsync switch is enabled.
  if (!await syncCopiedDataToDisk(force: fastCopyUsed)) {
    return DownloadMigrationResult(
      movedEntries: copied,
      skippedEntries: skipped,
      failures: <String>[...failures, '目标写回失败，已保留全部源文件'],
      stopped: stopped,
      failedNames: failedNames,
      cleanupPendingNames:
          readyToClean.map((entry) => p.basename(entry.path)).toList(),
      allowCopyFallback: allowCopyFallback,
      spaceReason: spaceReason,
    );
  }

  if (readyToClean.isNotEmpty) {
    reportCleanupProgress('正在清理旧目录', force: true);
  }

  // 092 步骤 2：`cleanup` 段 = 删源 worker 池的起止。
  //
  // 只覆盖默认模式（`_copyThenCleanUp`）的这一段：低存储模式边搬边删，删源在
  // copy worker 里，已经算进 `copy`，这里保持 0 —— 不要为了"看起来有数"把
  // move 模式的 copy 再拆一次，那会让两段的定义按模式漂移。
  final cleanupWatch = Stopwatch()..start();
  final cleanupWorkers = <MigrationFileCleanupWorker>[];
  try {
    final lanes =
        readyToClean.isEmpty ? 0 : _migrationConcurrency(readyToClean.length);
    if (!kCopyKeepSourceEnabled && IOOverrides.current == null) {
      for (var i = 0; i < lanes; i++) {
        cleanupWorkers.add(await MigrationFileCleanupWorker.start(
          progressInterval: debugMigrationCleanupProgressInterval,
        ));
      }
    }
    await Future.wait(<Future<void>>[
      for (var i = 0; i < lanes; i++)
        cleanWorker(cleanupWorkers.isEmpty ? null : cleanupWorkers[i]),
    ]);
  } finally {
    await Future.wait(cleanupWorkers.map((worker) => worker.close()));
    downloadMigrationTimingProbe.recordCleanup(cleanupWatch.elapsed);
  }

  // 清理阶段没跑到的条目同样是"已复制未清理"，必须继续持久化。
  if (stopped) {
    for (var i = nextClean; i < readyToClean.length; i++) {
      final name = p.basename(readyToClean[i].path);
      if (!stillPending.contains(name)) stillPending.add(name);
    }
  }

  return DownloadMigrationResult(
    movedEntries: copied,
    skippedEntries: skipped,
    failures: <String>[...failures, ...cleanupFailures],
    stopped: stopped,
    failedNames: <String>[...failedNames, ...cleanupFailedNames],
    cleanupPendingNames: stillPending,
    allowCopyFallback: allowCopyFallback,
    spaceReason: spaceReason,
  );
}

/// 把 [from] 下的全部顶层条目**复制**到 [to]，**源一个都不删**。
///
/// ## 与 [migrateDownloadEntries] 的区别（很重要）
///
/// 那个是"搬"：复制成功后**会清理源**。这个只复制。用在「原应用下载目录」
/// 选了"复制到本应用"的场景 —— 用户想摆脱对原目录与权限的依赖，
/// 但**原应用的数据必须原封不动**，所以这里绝不删除任何源文件。
///
/// 目标根**全新**（不存在，或只含 `.nomedia` / `download.db*`）时，内容条目
/// 走文件级快路径（4 worker，见 [_copyToAppByFastPath]）；目标已有任何内容时
/// 退回逐条目粒度：已存在同名条目就跳过，不会重复复制，也不会覆盖。
/// 两条路径都允许重复执行。
///
/// `download.db` **会**被一起复制：只看漫画文件的话，本应用并不认识这些
/// 目录（记录在库里），复制过来也读不出来。它属于根级控制文件，永远走
/// 条目级语义（快路径的 plan 会把根级 `download.db*` 当元数据过滤）。
///
/// [beforeCopy] 在**空间闸门通过、目标目录已建好、第一个内容条目出现之前**
/// 调用一次。它存在的唯一理由：调用方（`startCopy`）必须在这时写 `.nomedia`。
/// 不能在调用方里写（那会早于本函数内部的空间闸门 ⇒ 拒绝时目标里多出一个
/// 标记，破坏 MF-1「拒绝时目标零新建内容」），也不能更晚（复制期间目标根
/// 已经在被 MediaScanner 扫）。本文件是纯 IO 面，不 import `.nomedia`
/// 控制器，所以由调用方注入。
Future<DownloadMigrationResult> copyDirectoryContents({
  required String from,
  required String to,
  void Function(DownloadMigrationProgress progress)? onProgress,
  bool Function()? shouldStop,
  Future<void> Function(String targetPath)? beforeCopy,
}) async {
  final sourcePath = _normalize(from);
  final targetPath = _normalize(to);
  if (sourcePath.isEmpty || targetPath.isEmpty) {
    throw const DownloadMigrationException('源目录或目标目录为空');
  }
  if (sourcePath == targetPath) {
    return const DownloadMigrationResult(
      movedEntries: 0,
      skippedEntries: 0,
      failures: <String>[],
      stopped: false,
    );
  }
  if (_isInside(sourcePath, targetPath)) {
    // 源在目标内部：复制/搬迁都会把目标自己卷进来，且清理阶段会误删目标。
    throw const DownloadMigrationException('源目录不能位于目标目录内部');
  }

  final source = Directory(sourcePath);
  if (!await source.exists()) {
    return const DownloadMigrationResult(
      movedEntries: 0,
      skippedEntries: 0,
      failures: <String>[],
      stopped: false,
    );
  }
  // MF-4：这条入口（设置页「复制到本应用」→ `startCopy`）搬的是**原应用的
  // 下载目录**，量级与 16 GB 现场同阶，同样是"源不删 + 目标写满"的双份占用，
  // ENOSPC 时同样会留下半份副本。它必须过同一道闸门
  // （[checkCopyMigrationSpace]）—— **不复制一份判定逻辑**。
  //
  // ## 为什么这里也预扫（125 / G1 性能整改）
  //
  // 旧顺序是闸门自己 `scannedBytes: null` 量一遍源树，复制阶段再逐条目
  // `scanEntryForCopy` 量第二遍。现在先做**一次只读预扫**：
  // - 闸门直接吃 `totalBytes`（省掉它那一趟遍历 + 每文件 stat）；
  // - 复制段若走文件级快路径，`_fastCopyTree` 直接复用同一份清单（零 stat）；
  // - 目标不新鲜、回退逐条目时，预扫只影响闸门，条目级仍按原样补扫。
  //
  // 预扫只 `list` + `statSync`（见 [scanDownloadMigrationSource]），因此可以
  // 排在"拒绝时目标零字节"这条要求之前；`target.create` 仍在闸门之后。
  final prescan = await scanDownloadMigrationSource(
    from: sourcePath,
    to: targetPath,
  );
  final copySpace = await checkCopyMigrationSpace(
    from: sourcePath,
    to: targetPath,
    scannedBytes:
        prescan != null && prescan.totalBytesKnown ? prescan.totalBytes : null,
  );
  LogManager.addLog(
    LogLevel.info,
    'DownloadMigration',
    '复制前空间预检（复制到本应用）：${copySpace.toLogLine}',
  );
  if (!copySpace.allowed) {
    throw DownloadMigrationException(copySpace.errorMessage);
  }
  final target = Directory(targetPath);
  if (!await target.exists()) {
    await target.create(recursive: true);
  }
  await _cleanupPartialArtifacts(targetPath);
  // 目标根已就绪、闸门已过、还没有任何内容条目：这是写 `.nomedia` 的唯一
  // 安全窗口（见本函数文档）。
  if (beforeCopy != null) {
    await beforeCopy(targetPath);
  }

  final List<FileSystemEntity> entries;
  try {
    entries = (await source.list(followLinks: false).toList())
        // 080 复查 should 1：`.nomedia` 是扫描隔离标记，不是"作品"。
        // 它被复制过去会让用户看到一个名叫 .nomedia 的条目，也会让"复制了几项"
        // 的计数多 1；目标根的标记由 `DownloadMediaVisibility` 单独写。
        .where((e) => p.basename(e.path) != kNoMediaFileName)
        // 与 [migrateDownloadEntries] 同一条过滤：目标在源内部时，
        // 跳过"通往目标的那条路径"（否则复制会自我递归，把刚复制出来的
        // 内容再复制一遍，直到撑满磁盘）。
        .where((e) => !_isOnPathToTarget(e.path, targetPath))
        .toList();
  } catch (e) {
    throw DownloadMigrationException('无法读取源目录：${_describe(e)}');
  }

  // G1 性能整改：目标根全新时，内容走文件级快路径（4 worker / 128 KiB 切片 /
  // 复用入口预扫清单）。返回 null = **不适用**（目标不新鲜、有测试注入、源里
  // 只有控制文件），此时原样执行下面的逐条目循环 —— 冲突三选项与失败隔离
  // 全在那条路上，一个都不改。
  final fastPathResult = await _copyToAppByFastPath(
    sourcePath: sourcePath,
    targetPath: targetPath,
    entries: entries,
    prescan: prescan,
    onProgress: onProgress,
    shouldStop: shouldStop,
  );
  if (fastPathResult != null) {
    return fastPathResult;
  }

  var copied = 0;
  var skipped = 0;
  final failures = <String>[];
  final failedNames = <String>[];
  var stopped = false;
  // 下面是**逐条目回退路径**（快路径已在上方返回）。进度单位同样是
  // **文件数**（这条入口与 M4 共用面板/通知）；条目级没有整树清单，
  // 所以文件数是逐条现学的：能顺带拿到的（判等 / 复制前扫）一律复用，
  // 拿不到才补一次「只数文件不 stat」的遍历。
  final fileCounts = <String, int>{};
  var totalFiles = 0;
  var processedFiles = 0;

  /// 取（并记住）条目的文件数；缺失时只数文件。
  Future<int> fileCountOf(FileSystemEntity entity) async {
    final known = fileCounts[entity.path];
    if (known != null) return known;
    final count = await _countEntryFiles(entity);
    fileCounts[entity.path] = count;
    totalFiles += count;
    return count;
  }

  for (var i = 0; i < entries.length; i++) {
    if (shouldStop?.call() ?? false) {
      stopped = true;
      break;
    }
    final entry = entries[i];
    final name = p.basename(entry.path);
    final destinationPath = p.join(targetPath, name);
    // 078 §P0-2：`download.db` 是**唯一例外** —— 目标已存在即跳过，不参与
    // 类型/字节裁决。原因很具体：第二次运行时源 db 已被应用写过（多了一条
    // 下载记录、字节变了），按 size 裁决必然不匹配，于是把整批复制记成失败
    // 并中断，用户看到"复制失败"却什么也修不了。
    if (name == kDownloadDatabaseFileName) {
      if (await _exists(destinationPath)) {
        skipped++;
        processedFiles += await fileCountOf(entry);
        continue;
      }
    } else {
      var matchedFiles = 0;
      if (await _entityMatches(
        entry,
        destinationPath,
        onSourceFiles: (count) => matchedFiles = count,
      )) {
        // 已经复制过（且内容一致）就跳过：重复执行不会重复占用空间，
        // 也不会覆盖用户改过的内容。
        skipped++;
        if (fileCounts[entry.path] == null) {
          fileCounts[entry.path] = matchedFiles;
          totalFiles += matchedFiles;
        }
        processedFiles += fileCounts[entry.path]!;
        continue;
      }
      if (await _exists(destinationPath)) {
        // 本场景的契约是"源一个都不删、目标不覆盖"：隔离会产生用户不理解的
        // 副本，所以只记失败、**不隔离、不复制、不删源**（078 §6.3 决策）。
        failures.add('$name: 目标已存在且内容不匹配，未覆盖');
        failedNames.add(name);
        processedFiles += await fileCountOf(entry);
        continue;
      }
    }
    var entryTotal = 0;
    int? entryFiles;
    try {
      if (debugMigrationEntryFails?.call(name) ?? false) {
        throw FileSystemException('测试注入：复制失败', entry.path);
      }
      // 与 M4 同一条链：一次扫描同时拿到总字节 + 逐文件大小 + 文件数。
      final scan = await scanEntryForCopy(entry);
      entryTotal = scan.bytes;
      entryFiles = scan.sizes.length;
      if (fileCounts[entry.path] == null) {
        fileCounts[entry.path] = entryFiles;
        totalFiles += entryFiles;
      }
      await _copyEntity(entry, destinationPath,
          totalBytes: entryTotal,
          fileSizes: scan.sizes,
          onBytes: onProgress == null
              ? null
              : (processed, total) {
                  // 完成值由下面的条目结束回调统一报，避免重复回调。
                  if (processed >= total) return;
                  onProgress(
                    DownloadMigrationProgress(
                      completed: processedFiles,
                      total: totalFiles,
                      currentEntry: name,
                      phase: DownloadMigrationPhase.copying,
                      currentEntryBytes: processed,
                      currentEntryTotalBytes: total,
                    ),
                  );
                });
      copied++;
    } catch (e) {
      failures.add('$name: ${_describe(e)}');
      failedNames.add(name);
    }
    // 078 复查 S1：**每条条目只发一次完成回调**。
    //
    // 旧实现在成功分支里额外发了一次 `completed: i`，紧接着这里又发 `i+1` ——
    // 同一条目两次进度，进度条会先停后跳，`completed` 序列也不再严格递增
    // （HEAD 只有这里一次）。现在统一由这一处上报，并把条目字节一并带上，
    // 避免为了拿字节而在成功分支再补一次回调。
    //
    // 失败的条目也算"处理过"（与旧的 `i + 1` 口径一致），文件数同样计入，
    // 否则最后一帧到不了 100%。
    processedFiles += entryFiles ?? await fileCountOf(entry);
    onProgress?.call(
      DownloadMigrationProgress(
        completed: processedFiles,
        total: totalFiles,
        currentEntry: name,
        phase: DownloadMigrationPhase.copying,
        currentEntryBytes: entryTotal,
        currentEntryTotalBytes: entryTotal,
      ),
    );
  }

  return DownloadMigrationResult(
    movedEntries: copied,
    skippedEntries: skipped,
    failures: failures,
    stopped: stopped,
    failedNames: failedNames,
  );
}

/// 「复制到本应用」的文件级快路径分派（G1 性能整改）。
///
/// 返回 null = **不适用**，调用方必须原样走逐条目循环：
/// - 源里只有 `download.db*` 这类控制文件（没有内容可并发）；
/// - 目标根不新鲜（[isFastCopyTargetFresh] 为 false）—— 有任何同名内容时，
///   "跳过 / 记失败 / 不覆盖"这套冲突语义只能由条目级路径裁决；
/// - 有测试注入 seam（与 [_canUseFastCopy] 同一组开关，保证既有安全网单测
///   测的仍是它声称的那条链）。
///
/// 适用时：
/// - **内容条目**交给 [runFastCopy]：4 worker 并发、128 KiB 切片、每 worker
///   复用读缓冲；`prescan` 完整时直接复用它的清单（复制期零 stat）；
/// - **根级控制文件**（`download.db*`；`.nomedia` 不在源清单里）仍按条目级
///   语义处理 —— 本入口要复制 `download.db`，而快路径的 plan 会把它当元数据
///   过滤掉（那是迁移路径的契约，不能为这条入口改）；
/// - 源一个都不删。
///
/// 取消 / 单文件失败时，未完成的**顶层条目**整条撤掉（源不动）：快路径直接
/// 写正式名，不撤就会在目标里留下"半份副本"，而本入口重跑时对"目标已存在且
/// 内容不匹配"只记失败、不覆盖也不隔离 —— 那条目会永久卡住。条目级路径用
/// staging + rename 保证了"正式名要么完整、要么不存在"，这里用删除补回同一
/// 语义；已完成的条目原样保留。
Future<DownloadMigrationResult?> _copyToAppByFastPath({
  required String sourcePath,
  required String targetPath,
  required List<FileSystemEntity> entries,
  required DownloadMigrationScanPlan? prescan,
  required void Function(DownloadMigrationProgress progress)? onProgress,
  required bool Function()? shouldStop,
}) async {
  final metaEntries = <FileSystemEntity>[];
  final contentEntries = <FileSystemEntity>[];
  for (final entry in entries) {
    final name = p.basename(entry.path);
    if (name == kNoMediaFileName) continue; // 防御：上游已过滤
    if (isFastCopyMetaName(name)) {
      metaEntries.add(entry);
    } else {
      contentEntries.add(entry);
    }
  }
  if (contentEntries.isEmpty) return null;
  // Windows 的大小写不敏感文件系统：内容条目若与根级控制文件**仅大小写不同**
  // （`Download.db` vs `download.db`），快路径直接写正式名会覆盖目标里的控制
  // 文件。Android（ext4/FUSE）区分大小写，不触发这条；桌面构建退回逐条目，
  // 保持旧路径"已存在且不匹配 ⇒ 记失败、不覆盖"的语义。
  if (Platform.isWindows &&
      contentEntries.any(
        (entry) => isFastCopyMetaName(p.basename(entry.path).toLowerCase()),
      )) {
    return null;
  }
  if (!await _canUseFastCopy(
    targetPath: targetPath,
    // 本入口没有"待清理集合"：每次运行都是独立的一次"只复制"。
    cleanupEntries: null,
    entries: contentEntries,
  )) {
    return null;
  }

  // 控制文件的文件数先算出来：快路径的进度分母必须从一开始就是最终值，
  // 否则先报 1/1（100%）再回落到 1/5,776，controller 的单调钳制会把它锁死。
  final fileCounts = <String, int>{};
  var metaFiles = 0;
  for (final entry in metaEntries) {
    try {
      final count = await _countEntryFiles(entry);
      fileCounts[entry.path] = count;
      metaFiles += count;
    } catch (_) {
      // 控制文件名落到一个读不了的目录上（极罕见）：交回逐条目路径，
      // 让失败按条目隔离，而不是把整批任务打死在分派阶段。
      return null;
    }
  }

  final failures = <String>[];
  final failedNames = <String>[];
  var movedEntries = 0;
  var skippedEntries = 0;
  var stopped = false;
  var processedFiles = 0;
  var totalFiles = metaFiles;
  var lastCompleted = -1;
  var lastEntry = '';

  void report(
    int completed,
    int total,
    String name, {
    int currentBytes = 0,
    int currentTotal = 0,
  }) {
    lastCompleted = completed;
    lastEntry = name;
    final sink = onProgress;
    if (sink == null) return;
    sink(DownloadMigrationProgress(
      completed: completed,
      total: total,
      currentEntry: name,
      phase: DownloadMigrationPhase.copying,
      currentEntryBytes: currentBytes,
      currentEntryTotalBytes: currentTotal,
    ));
  }

  final knownTree =
      debugFastCopyIgnoreKnownTree ? null : prescan?._fastCopyTree;
  LogManager.addLog(
    LogLevel.info,
    'DownloadMigration',
    '复制到本应用：目标全部为新建，走文件级快路径'
        '（plan=${knownTree == null ? 'scan' : 'reused'}）',
  );

  final FastCopyResult fastResult;
  try {
    fastResult = await runFastCopy(
      sourceRoot: sourcePath,
      targetRoot: targetPath,
      knownTree: knownTree,
      shouldStop: shouldStop,
      // **保留「每文件一帧」**：`startCopy` 的停止按钮由进度监听触发
      // （监听者看到 `completed > 0` 才 `requestStop`）。默认 50 ms 时间片
      // 在小数据集上会把中间帧全部压掉，取消就永远不会生效 —— 这是行为
      // 等价的一部分，不能为了少几帧把取消弄坏。
      progressIntervalMs: 0,
      onProgress: onProgress == null
          ? null
          : (progress) => report(
                progress.doneFiles,
                progress.totalFiles + metaFiles,
                progress.currentRel,
                currentBytes: progress.currentFileBytes,
                currentTotal: progress.currentFileTotalBytes,
              ),
    );
  } on FileSystemException catch (e) {
    // 扫描 / 建目录失败发生在任何文件写完之前（`_scan` / `_planFromKnownTree`
    // 早于 mkdir；mkdir 本身逐目录 catch）。仍按 `_copyThenCleanUp` 的口径
    // 回退条目级：让单点失败只影响单条条目，不打死整批任务。
    LogManager.addLog(
      LogLevel.warning,
      'DownloadMigration',
      '复制到本应用：快速复制准备失败，回退条目级路径：${e.message}',
    );
    // 防御：万一异常发生在 mkdir 之后，先把内容条目的目标清掉再回退，
    // 否则条目级路径会把空目录判成"目标已存在且内容不匹配"。
    for (final entry in contentEntries) {
      await _discardIncompleteCopyTarget(
        p.join(targetPath, p.basename(entry.path)),
      );
    }
    return null;
  }

  downloadRenameDiagnostics
    ..fastCopyUsed = true
    ..fastCopyFiles = fastResult.files
    ..fastCopyBytes = fastResult.bytes
    ..fastCopyPlanReused = fastResult.planReused
    ..fastCopyDirectorySpread = fastResult.directoriesSpread;
  LogManager.addLog(
    LogLevel.info,
    'DownloadMigration',
    '快速复制${fastResult.isSuccess ? '完成' : '中止'}（复制到本应用）：'
        'files=${fastResult.files}/${fastResult.totalFiles} '
        'bytes=${fastResult.bytes}/${fastResult.totalBytes} '
        'cancelled=${fastResult.cancelled} '
        'failures=${fastResult.failures.length} '
        'plan=${fastResult.planReused ? 'reused' : 'scan'}',
  );

  totalFiles = fastResult.totalFiles + metaFiles;
  // 进度账本要接上快路径已经写出的文件数，否则下面第一个控制文件帧会从
  // `completed=1` 重新开始 —— 分数被 controller 的单调钳制托住，但
  // `completed` 字段本身会从 5,774 掉到 1，UI 的"已复制 N 个文件"会跳回去。
  processedFiles = fastResult.files;
  failures.addAll(fastResult.failures);
  failedNames.addAll(fastResult.failedEntries);
  movedEntries += fastResult.completedEntries.length;
  stopped = fastResult.cancelled;

  // 撤掉未完成条目（取消 / 单文件失败 / 目录建失败）。目标开跑前已判"全新"，
  // 所以这些路径只可能是本次写下的；删除不会碰到用户原有内容。
  for (final entry in contentEntries) {
    final name = p.basename(entry.path);
    if (fastResult.completedEntries.contains(name)) continue;
    if (!await _discardIncompleteCopyTarget(p.join(targetPath, name))) {
      failures.add('$name: 未完成条目未能撤掉（目标可能残留半份副本）');
      failedNames.add(name);
    }
  }

  // 根级控制文件：与旧循环同一套语义。取消时和旧循环一样 —— 还没轮到的跳过。
  if (!stopped) {
    for (final entry in metaEntries) {
      final name = p.basename(entry.path);
      final destinationPath = p.join(targetPath, name);
      final knownFiles = fileCounts[entry.path] ?? 1;
      if (name == kDownloadDatabaseFileName) {
        if (await _exists(destinationPath)) {
          skippedEntries++;
          processedFiles += knownFiles;
          report(processedFiles, totalFiles, name);
          continue;
        }
      } else {
        if (await _entityMatches(entry, destinationPath)) {
          skippedEntries++;
          processedFiles += knownFiles;
          report(processedFiles, totalFiles, name);
          continue;
        }
        if (await _exists(destinationPath)) {
          failures.add('$name: 目标已存在且内容不匹配，未覆盖');
          failedNames.add(name);
          processedFiles += knownFiles;
          report(processedFiles, totalFiles, name);
          continue;
        }
      }
      var entryTotal = 0;
      var entryFiles = knownFiles;
      try {
        final scan = await scanEntryForCopy(entry);
        entryTotal = scan.bytes;
        entryFiles = scan.sizes.length;
        if (entryFiles != knownFiles) {
          // 预扫之后源被外部改动：以复制前这次扫描为准，把分母修正到同一口径。
          totalFiles += entryFiles - knownFiles;
          fileCounts[entry.path] = entryFiles;
        }
        await _copyEntity(
          entry,
          destinationPath,
          totalBytes: entryTotal,
          fileSizes: scan.sizes,
          onBytes: onProgress == null
              ? null
              : (processed, total) {
                  // 完成值由下面的条目结束上报统一报，避免重复回调。
                  if (processed >= total) return;
                  report(processedFiles, totalFiles, name,
                      currentBytes: processed, currentTotal: total);
                },
        );
        movedEntries++;
      } catch (e) {
        failures.add('$name: ${_describe(e)}');
        failedNames.add(name);
      }
      processedFiles += entryFiles;
      report(processedFiles, totalFiles, name,
          currentBytes: entryTotal, currentTotal: entryTotal);
    }
  }

  // 最后一帧必须到 100%（T13：`total` / `completed` 都是**文件数**）。
  // 成功路径上快路径 / 控制文件已经报过完成帧，这里只在有失败或 0 文件等
  // 边角情形补齐；取消时保持部分值，不伪造成完成。
  if (!stopped && onProgress != null && lastCompleted != totalFiles) {
    report(totalFiles, totalFiles, lastEntry);
  }

  return DownloadMigrationResult(
    movedEntries: movedEntries,
    skippedEntries: skippedEntries,
    failures: failures,
    stopped: stopped,
    failedNames: failedNames,
  );
}

/// 撤掉快路径留下的**未完成顶层条目**（源不动）。
///
/// 目标在快路径开跑前被 [isFastCopyTargetFresh] 判为"全新"，所以
/// `target/<name>` 只可能是本次运行写下的。返回 false = 尝试过但删不掉
/// （调用方据此把它记进 failures，让"重跑会卡住"这件事当场可见）。
Future<bool> _discardIncompleteCopyTarget(String path) async {
  try {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return true;
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else {
      await File(path).delete();
    }
    return true;
  } catch (_) {
    LogManager.addLog(
      LogLevel.warning,
      'DownloadMigration',
      '复制到本应用：未完成条目撤不掉（源不受影响）：${p.basename(path)}',
    );
    return false;
  }
}

/// 复制后核对通过、但**目标为空壳**（源非空、目标 0 文件）时抛出（082 P3）。
///
/// 单独一个类型是为了让 `_moveEntryByEntry` 能把它和"普通条目失败"分开：
/// 普通失败继续搬下一条，空壳必须**中止整轮**（最多再丢当前并发批）。
class DownloadMigrationEmptyTargetException extends DownloadMigrationException {
  const DownloadMigrationEmptyTargetException(
    this.name, {
    this.sourceFiles = 0,
  }) : super('搬移校验失败：$name 目标为空；源已保留');

  /// 条目的 basename（不含路径）。
  final String name;

  /// 校验时源侧的文件数（日志用）。
  final int sourceFiles;
}

/// 下载目录迁移失败（参数非法等，条目级失败走 [DownloadMigrationResult.failures]）。
class DownloadMigrationException implements Exception {
  const DownloadMigrationException(this.message,
      {this.rollbackFailures = const <String>[]});

  final String message;

  /// 保留字段：当前实现不做回滚（失败条目留在原处更利于续传），
  /// 恒为空列表，仅为兼容既有调用方的展示逻辑。
  final List<String> rollbackFailures;

  @override
  String toString() => message;
}

/// [from] 中是否还有待迁移的漫画条目（忽略 `download.db`）。
///
/// "还有没有活要干"的唯一判据，比持久化"已迁移清单"更可靠：
/// 文件系统的实际状态就是唯一真相，应用被杀掉重启后依然成立。
///
/// [to]（可选）是这次迁移的**目标目录**。传了它才会把"目标在源目录内部"时
/// **通往目标的那条路径**排除掉 —— 那种配置下（真机实证：源
/// `/storage/emulated/0/1/pica`、目标 `/storage/emulated/0/1/pica/picakeep/download`），
/// `picakeep/` 这一层**永远留在源目录里**（它不可能被搬走，搬走就等于搬目标自己）。
///
/// ⚠️ 不排除它的后果很具体：内容其实已经**全部搬完**（真机实测旧目录只剩
/// `download.db` 与 `picakeep/`、体积 3.7 G 已全在新目录），完成判定却永远为真
/// ⇒ 用户反复看到「转移未完成」，续传记录也永远销不掉。
///
/// 078 §P0-1：这是 [downloadEntriesState] 的**保守 bool 包装**
/// （`pending || unknown` 都算"还有活"）。旧 UI 因此不会把"读不到"误报成
/// "已全部在新目录"；controller 必须用三态，不得用这个 bool 清 pending。
Future<bool> hasPendingDownloadEntries(String from, {String? to}) async {
  final state = await downloadEntriesState(from, to: to);
  return state != DownloadEntriesState.empty;
}

/// [from] 里"还有没有待迁移条目"的三态判定（078 §P0-1）。
///
/// 判据：
/// - 源目录不存在，但**父目录存在** → [DownloadEntriesState.empty]
///   （目录被删干净了 = 迁移完成）；
/// - 源目录不存在且**父目录也不存在** → [DownloadEntriesState.unknown]
///   （SD 卡拔出 / 挂载点消失 / 权限丢失，**不得**当空）；
/// - 目录可读且只剩 `download.db` / 通往目标的路径 → `empty`；还有条目 → `pending`；
/// - 空路径（配置被清空 / 路径解析失败）→ `unknown`（**不是** `empty`）；
/// - 任何读取异常 → `unknown`。
///
/// ⚠️ `empty` **只是"条目搬完了"**，不等于"旧目录可以随手删"：`download.db` 被
/// 刻意排除在待迁移内容之外（T9），copy 模式下它永远不会被搬走或删掉。
/// 要判断"这次迁移是不是无条件完成"，必须再叠加
/// [downloadSourceDatabaseRetention]（见那里的两维判据）。
Future<DownloadEntriesState> downloadEntriesState(String from,
    {String? to}) async {
  final sourcePath = _normalize(from);
  if (sourcePath.isEmpty) {
    // 复查 S3：空路径不是"确认空"，是"读不到" —— 与 `unknown` 的铁律一致。
    // 旧实现返回 `empty`，会让"配置被清空/路径解析失败"被当成"迁移完成"，
    // 从而静默清掉 pending 记录。
    return DownloadEntriesState.unknown;
  }
  final targetPath = _normalize(to ?? '');
  final source = Directory(sourcePath);
  try {
    if (!await source.exists()) {
      final parentExists = await Directory(p.dirname(sourcePath)).exists();
      return parentExists
          ? DownloadEntriesState.empty
          : DownloadEntriesState.unknown;
    }
    await for (final entity in source.list(followLinks: false)) {
      if (p.basename(entity.path) == kDownloadDatabaseFileName) {
        continue;
      }
      // 085 B7：库的自动备份不是待迁移内容。
      if (_isDownloadDatabaseBackupName(p.basename(entity.path))) {
        continue;
      }
      // P12：WAL / SHM / journal / seed 半成品也不是漫画内容；快路径不复制
      // 它们，因此三态判定必须同样忽略，否则源根只剩一个 `-wal` 时永远 pending。
      if (_isDownloadDatabaseAuxName(p.basename(entity.path))) {
        continue;
      }
      // 080 P2：`.nomedia` 是扫描隔离标记，不是待迁移内容。不排除的话，
      // 迁移后旧根只剩它时三态会永远判 `pending`，续传记录永远销不掉。
      if (p.basename(entity.path) == kNoMediaFileName) {
        continue;
      }
      if (targetPath.isNotEmpty && _isOnPathToTarget(entity.path, targetPath)) {
        continue;
      }
      return DownloadEntriesState.pending;
    }
    return DownloadEntriesState.empty;
  } catch (_) {
    // 读不到就按"无法确认"处理：宁可多提示一次，也不能丢续传记录。
    return DownloadEntriesState.unknown;
  }
}

/// 源根 `download.db` 是否还留在旧目录（收尾判定的**第二个维度**）。
///
/// 为什么必须有这一维：[downloadEntriesState] 按设计把 `download.db` 排除在
/// "待迁移内容"之外（它不是作品条目，T9），于是"条目全搬完、只剩一个库"会被
/// 判成 `empty`。把 `empty` 直接说成"迁移完成"，用户就可能把旧目录删掉，
/// 连带删掉唯一一份迁移前记录（copy 模式从不删也不搬它）。
///
/// 所以收尾的完整判据是 **(state, retention) 两维**：
/// - `state == empty && !retention.hasRecords` ⇒ 无条件完成；
/// - `state == empty && retention.hasRecords` ⇒ 内容搬完了，但**必须**告知
///   "旧目录仍保留 download.db"，见 [DownloadMigrationResult.completionCaveat]。
class DownloadSourceDatabaseRetention {
  const DownloadSourceDatabaseRetention({required this.retained, this.rows});

  /// 源根 `download.db` 还在。
  final bool retained;

  /// 行数；`null` = 库在但读不出（损坏 / 权限不足）。
  final int? rows;

  /// 旧目录里确实存在可能被用户误删的记录。
  ///
  /// 读不出行数时按"有记录"处理：宁可多提示一次，也不能让人以为旧目录是空的。
  bool get hasRecords => retained && (rows == null || (rows ?? 0) > 0);
}

/// 只读探测 `from/download.db` 是否仍存在及其行数；**不抛**。
///
/// 与 [downloadEntriesState] 的关系见 [DownloadSourceDatabaseRetention]：
/// 前者回答"还有没有待迁移条目"，这条回答"旧目录里还有没有记录副本"。
Future<DownloadSourceDatabaseRetention> downloadSourceDatabaseRetention(
    String from) async {
  final sourcePath = _normalize(from);
  if (sourcePath.isEmpty) {
    return const DownloadSourceDatabaseRetention(retained: false);
  }
  try {
    if (!await File(p.join(sourcePath, kDownloadDatabaseFileName)).exists()) {
      return const DownloadSourceDatabaseRetention(retained: false);
    }
  } catch (_) {
    // 连存在性都问不出来时**不能**假设"已经清了"：那会让提示消失、库被误删。
    return const DownloadSourceDatabaseRetention(retained: true);
  }
  final probe = await _probeDownloadDatabase(sourcePath);
  return DownloadSourceDatabaseRetention(
    retained: true,
    rows: probe.kind == _DownloadDatabaseProbeKind.readable ? probe.rows : null,
  );
}

/// [from] 下是否有任何可迁移的内容（含 `download.db`）。
///
/// 刻意把 db 也算作内容：只要旧目录里还留着库，就说明这里曾是下载目录，
/// 换目录时值得提示一次。
///
/// 080 P2：`.nomedia`（扫描隔离标记）**不算内容**。它会被迁移当普通条目搬走，
/// 若清理阶段删源失败，旧目录就只剩它 —— 不排除的话用户会永远看到
/// "这里还有可迁移内容"。
Future<bool> hasMigratableDownloadContent(String from) async {
  final sourcePath = _normalize(from);
  if (sourcePath.isEmpty) {
    return false;
  }
  final source = Directory(sourcePath);
  try {
    if (!await source.exists()) {
      return false;
    }
    await for (final entity in source.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name == kNoMediaFileName ||
          _isDownloadDatabaseBackupName(name) ||
          _isDownloadDatabaseAuxName(name)) {
        continue;
      }
      return true;
    }
    return false;
  } catch (_) {
    // 读不到就当作"没有"，避免用无法确认的信息去打扰用户。
    return false;
  }
}

/// 源库 [from]/download.db 里是否还有下载记录（081 §5.5）。
///
/// 只读打开，找 `download` 表的记录数 / 体积；`null` = 无法判定
/// （库不存在返回 `false`，读失败 / 表不存在返回 `null`）。
///
/// 为什么必须查它：`hasPendingDownloadEntries` **排除了 `download.db`**。
/// 源目录的 470 本已被搬空、只剩一个 470 条的库时，它返回 false，据此跳过
/// seed 就会让新目录新建空库 ⇒ **470 条记录全部消失**。这就是真机事故的形态。
Future<bool?> sourceDownloadDatabaseHasRecords(String from) async {
  return runMigrationIo(() => _sourceDownloadDatabaseHasRecordsHere(from));
}

Future<bool?> _sourceDownloadDatabaseHasRecordsHere(String from) async {
  final sourcePath = _normalize(from);
  if (sourcePath.isEmpty) {
    return null;
  }
  final dbFile = File(p.join(sourcePath, kDownloadDatabaseFileName));
  try {
    if (!await dbFile.exists()) {
      return false;
    }
  } catch (_) {
    return null;
  }
  Database? db;
  try {
    db = sqlite3.open(dbFile.path, mode: OpenMode.readOnly);
    final rows =
        db.select('select count(*) as c, sum(size) as s from download;');
    if (rows.isEmpty) {
      return false;
    }
    final row = rows.first;
    final count = row['c'] is num ? (row['c'] as num).toInt() : 0;
    final size = row['s'] is num ? (row['s'] as num).toDouble() : 0.0;
    return count > 0 || size > 0;
  } catch (_) {
    return null;
  } finally {
    db?.dispose();
  }
}

/// 搬一个条目：先试 rename，失败回退"复制 + 删源"（080 P1 加诊断，语义不变）。
///
/// 只有低存储模式（`_moveEntryByEntry`）会调用它。rename 成功/失败都记进
/// [downloadRenameDiagnostics]；失败时 `debugLastRenameFailure` 带
/// errno/message/from/to/entityType（内存 seam 可含全路径，日志只出 basename）。
Future<void> _moveEntity(FileSystemEntity entity, String destinationPath,
    {void Function(int processed, int total)? onBytes,
    int totalBytes = 0,
    bool allowCopyFallback = true}) async {
  // 080 P1：只在**低存储模式**走到这里（默认模式全程 `_copyEntity`）。
  final name = p.basename(entity.path);
  final injected = debugMigrationRenameFails?.call(name);
  try {
    if (injected != null) {
      throw FileSystemException(injected.message, entity.path, injected);
    }
    await entity.rename(destinationPath);
    downloadRenameDiagnostics.recordSuccess();
    onBytes?.call(totalBytes, totalBytes);
    return;
  } on FileSystemException catch (error) {
    // 跨文件系统无法 rename（EXDEV），回退到复制 + 删源。
    //
    // 080 P1：**只记诊断，不改回退语义** —— 下面照旧复制 + 删源。
    downloadRenameDiagnostics.recordFailure(DownloadRenameFailure(
      errorCode: error.osError?.errorCode,
      message: error.osError?.message ?? error.message,
      from: entity.path,
      to: destinationPath,
      entityType: _entityTypeLabel(entity),
    ));
  }
  // 082 P0：空间不足 / 未知 ⇒ **禁止**回退复制。rename 失败就报错保源：
  // "不搬" 是可接受的，"复制到一半删源" 不是。
  if (!allowCopyFallback) {
    downloadRenameDiagnostics.recordCopyFallbackBlocked();
    throw DownloadMigrationException('空间不足，无法回退复制；源已保留：$name');
  }
  downloadRenameDiagnostics.recordCopyFallback();
  await _copyEntity(entity, destinationPath,
      onBytes: onBytes, totalBytes: totalBytes);
  // 082 P1（核心）：复制返回不代表数据真的落盘了（scoped storage / FUSE 下
  // "复制成功但文件不存在" 有先例）。删源前必须核对「文件数 + 总字节」。
  final check = await _verifyCopied(entity, destinationPath);
  if (!check.ok) {
    downloadRenameDiagnostics.recordCopyVerifyFailure();
    if (check.sourceFiles > 0 && check.targetFiles == 0) {
      // 082 P3：源非空、目标 0 文件 = 空壳 ⇒ 整轮中止（最多再丢当前并发批）。
      downloadRenameDiagnostics.recordEmptyTarget();
      throw DownloadMigrationEmptyTargetException(
        name,
        sourceFiles: check.sourceFiles,
      );
    }
    throw DownloadMigrationException('复制后校验失败，源已保留：$name'
        '（源 ${check.sourceFiles} 文件 / 目标 ${check.targetFiles} 文件）');
  }
  await entity.delete(recursive: true);
}

/// 082 P1 / 129：核对源与目标是否一致，**删源的唯一依据**。
///
/// - 文件：两侧 `length()` 相等；
/// - 目录：两侧**都独立遍历**，文件集合相同（无新增/删除）且逐文件 size 相同；
/// - 源是空目录（`sourceFiles == 0`）⇒ `ok = true`：空目录搬过去还是空目录，
///   不能让它每轮都被判"校验失败"（`.picakeep_trash` 这类）。
/// - 读不到/异常 ⇒ `ok = false` 且 files/bytes 为 `-1`（**绝不**因为"读不到"
///   就放行删源）。
///
/// ## 为什么没有 `knownSource` 参数了（129 复查 must-fix 1）
///
/// 旧签名允许调用方把**复制期**的统计当源侧账本，省一次源树遍历。那是数据
/// 安全缺口：复制完成后源被外部改动（文件变大 / 新增文件），目标仍等于旧
/// 账本 ⇒ 判 ok ⇒ 删源 ⇒ 新增字节随源消失。参数直接删掉，让"信任旧账本"
/// 在类型层面无法表达。
///
/// 092 步骤 2：外面套一层计时（`verify` 段），判据**原封不动**留在
/// [_verifyCopiedUnmeasured]。套在外层而不是每个返回点埋点：这条函数有 6 个
/// 出口，逐个埋迟早漏；包一层只有一个出口。
Future<
    ({
      bool ok,
      int sourceFiles,
      int targetFiles,
      int sourceBytes,
      int targetBytes
    })> _verifyCopied(
  FileSystemEntity source,
  String destinationPath,
) {
  return _timedBy(
    downloadMigrationTimingProbe.recordVerify,
    () => _verifyCopiedUnmeasured(source, destinationPath),
  );
}

Future<
        ({
          bool ok,
          int sourceFiles,
          int targetFiles,
          int sourceBytes,
          int targetBytes
        })>
    _verifyCopiedUnmeasured(FileSystemEntity source, String destinationPath) {
  if (debugMigrationDirectorySummaryProbe != null ||
      debugMigrationFileSizeProbe != null ||
      IOOverrides.current != null) {
    return _verifyCopiedHere(source.path, destinationPath);
  }
  return _verifyCopiedInBackground(source.path, destinationPath);
}

typedef _CopyVerification = ({
  bool ok,
  int sourceFiles,
  int targetFiles,
  int sourceBytes,
  int targetBytes
});

Future<_CopyVerification> _verifyCopiedInBackground(
        String source, String target) =>
    runMigrationIo(() => _verifyCopiedHere(source, target));

Future<_CopyVerification> _verifyCopiedHere(
    String source, String destinationPath) async {
  try {
    final sourceType = await FileSystemEntity.type(source, followLinks: false);
    final targetType =
        await FileSystemEntity.type(destinationPath, followLinks: false);
    if (sourceType == FileSystemEntityType.file) {
      final sourceBytes = await File(source).length();
      if (targetType != FileSystemEntityType.file) {
        return (
          ok: false,
          sourceFiles: 1,
          targetFiles: 0,
          sourceBytes: sourceBytes,
          targetBytes: 0,
        );
      }
      final targetBytes = await File(destinationPath).length();
      return (
        ok: sourceBytes == targetBytes,
        sourceFiles: 1,
        targetFiles: 1,
        sourceBytes: sourceBytes,
        targetBytes: targetBytes,
      );
    }
    if (sourceType == FileSystemEntityType.directory) {
      // **源侧必须重新遍历**，不能用复制阶段写出的 `copySummary` 当账本。
      //
      // 旧实现（must-fix 1）拿复制期的文件数/字节数当"源侧快照"：复制完成后
      // 源被外部改动（文件变大、新增文件），目标仍等于旧账本 ⇒ verify 判 ok
      // ⇒ cleanup 删源 ⇒ **新增的字节随源一起消失**。唯一能发现"复制后源
      // 变了"的方式，就是此刻独立重走一遍源树。
      //
      // 目标侧同样独立遍历，两边都产出「相对路径 -> size」，逐文件比：
      // 只比文件数 + 总字节时，一个文件短写、另一个文件变长可以互相抵消。
      final sourceSummary = await _summarizeDirectory(source);
      if (targetType != FileSystemEntityType.directory) {
        return (
          ok: false,
          sourceFiles: sourceSummary.files,
          targetFiles: 0,
          sourceBytes: sourceSummary.bytes,
          targetBytes: 0,
        );
      }
      final targetSummary = await _summarizeDirectory(destinationPath);
      final ok = targetSummary.files == sourceSummary.files &&
          targetSummary.bytes == sourceSummary.bytes &&
          _sameFileSizes(sourceSummary.sizes, targetSummary.sizes) &&
          _sameDirectories(
              sourceSummary.directories, targetSummary.directories);
      return (
        ok: ok,
        sourceFiles: sourceSummary.files,
        targetFiles: targetSummary.files,
        sourceBytes: sourceSummary.bytes,
        targetBytes: targetSummary.bytes,
      );
    }
    return (
      ok: false,
      sourceFiles: 0,
      targetFiles: 0,
      sourceBytes: 0,
      targetBytes: 0,
    );
  } catch (_) {
    return (
      ok: false,
      sourceFiles: -1,
      targetFiles: -1,
      sourceBytes: -1,
      targetBytes: -1,
    );
  }
}

/// 082 P1：丢掉「本次新复制」的坏目标（`:copyThenCleanUp` 校验失败时）。
///
/// 不丢的后果：下一轮 `_entityMatches` 不匹配 → `_isolateConflict` 把它改名成
/// `*.conflict_*` 再复制一份，重试几次就是多份残次副本。
///
/// 删不掉就改名成 `.__picakeep_partial__`，交给 `_cleanupPartialArtifacts`。
/// **只能用于本次新复制**：来自上次运行的目标可能含用户改动（085 C3）。
Future<void> _discardBadTarget(String destinationPath) async {
  try {
    final entity = await _entityAt(destinationPath);
    if (entity == null) return;
    await entity.delete(recursive: true);
    return;
  } catch (_) {
    // 删不掉：改名成 staging，交给下一轮的 _cleanupPartialArtifacts。
  }
  final stagingPath = stagingPathFor(destinationPath);
  try {
    final leftover = await _entityAt(stagingPath);
    if (leftover != null) {
      await leftover.delete(recursive: true);
    }
    final entity = await _entityAt(destinationPath);
    if (entity == null) return;
    if (entity is Directory) {
      await retryWindowsRename(
          () => Directory(destinationPath).rename(stagingPath));
    } else if (entity is File) {
      await retryWindowsRename(() => File(destinationPath).rename(stagingPath));
    }
  } catch (_) {
    // 连改名都失败：留着，下一次 _entityMatches 会判不匹配走隔离，至少不删源。
  }
}

/// 复制阶段实际写出的文件数与字节数，以及**逐文件**写出字节。
///
/// `sizes` 的 key 是**相对条目根**的路径（与 `scanEntryForCopy` 同一套 key），
/// value 是这次复制实际写出的字节数。
///
/// 为什么必须逐文件：只记 `files`/`bytes` 时，「一个文件短写、另一个文件
/// 变长」会在总数上抵消，复制阶段的交叉校验与删源前的 verify 都会被骗过。
/// 注意：verify **不再**把这份统计当源侧账本（源可能被外部改动，必须重走
/// 源树），它只用于复制阶段的零额外 IO 交叉校验。
class _CopySummary {
  int files = 0;
  int bytes = 0;
  final Map<String, int> sizes = <String, int>{};
}

/// 只复制，不碰源文件。
///
/// 先复制到暂存名、完整后再改成正式名，保证目标里的正式名条目永远是完整副本。
Future<_CopySummary> _copyEntity(
  FileSystemEntity entity,
  String destinationPath, {
  void Function(int processed, int total)? onBytes,
  int totalBytes = 0,

  /// 相对路径 -> 源文件大小（来自 [_scanEntry]）。给出后复制阶段不再 stat。
  Map<String, int>? fileSizes,
}) async {
  final local = isMigrationIoWorker ||
      IOOverrides.current != null ||
      // ignore: invalid_use_of_visible_for_testing_member
      debugTrackFileCopyInFlight ||
      debugMigrationAfterCopyPublish != null ||
      debugMigrationFileSizeProbe != null ||
      debugMigrationDirectorySummaryProbe != null ||
      hasLocalCopyDiagnostics ||
      debugMigrationSilentProgressOverride >= 0;
  if (!local) {
    final progress = ReceivePort();
    Object? callbackError;
    StackTrace? callbackStack;
    final subscription = progress.listen((message) {
      if (callbackError != null) return;
      try {
        final bytes = message as (int, int);
        onBytes?.call(bytes.$1, bytes.$2);
      } catch (error, stack) {
        callbackError = error;
        callbackStack = stack;
      }
    });
    try {
      final result = await _copyEntryInBackground(
          entity.path,
          entity is Directory,
          destinationPath,
          totalBytes,
          fileSizes,
          onBytes != null,
          progress.sendPort);
      if (callbackError != null) {
        Error.throwWithStackTrace(callbackError!, callbackStack!);
      }
      return result;
    } finally {
      await subscription.cancel();
      progress.close();
    }
  }
  return _copyEntityHere(entity, destinationPath,
      onBytes: onBytes, totalBytes: totalBytes, fileSizes: fileSizes);
}

Future<_CopySummary> _copyEntryInBackground(
        String source,
        bool directory,
        String destination,
        int total,
        Map<String, int>? sizes,
        bool report,
        SendPort progress) =>
    runMigrationIo(() async {
      final clock = Stopwatch()..start();
      var sent = -50;
      return _copyEntityHere(
          directory ? Directory(source) : File(source), destination,
          totalBytes: total,
          fileSizes: sizes,
          onBytes: !report
              ? null
              : (bytes, size) {
                  if (clock.elapsedMilliseconds - sent >= 50 || bytes >= size) {
                    sent = clock.elapsedMilliseconds;
                    progress.send((bytes, size));
                  }
                });
    });

Future<_CopySummary> _copyEntityHere(
  FileSystemEntity entity,
  String destinationPath, {
  void Function(int processed, int total)? onBytes,
  int totalBytes = 0,
  Map<String, int>? fileSizes,
}) async {
  final stagingPath = stagingPathFor(destinationPath);
  final leftover = await _entityAt(stagingPath);
  if (leftover != null) {
    await leftover.delete(recursive: true);
  }
  final summary = _CopySummary();
  await _copyEntityRaw(entity, stagingPath,
      onBytes: onBytes,
      totalBytes: totalBytes,
      summary: summary,
      fileSizes: fileSizes);
  await _timedBy(
    downloadMigrationTimingProbe.recordEntryRename,
    () => _renameTo(stagingPath, destinationPath),
  );
  // 082 测试 seam：此刻正式名已经可见，模拟"返回成功但内容没落盘"。
  final hook = debugMigrationAfterCopyPublish;
  if (hook != null) {
    await hook(destinationPath);
  }
  return summary;
}

Future<void> _copyEntityRaw(
  FileSystemEntity entity,
  String destinationPath, {
  void Function(int processed, int total)? onBytes,
  int totalBytes = 0,
  required _CopySummary summary,
  Map<String, int>? fileSizes,
}) async {
  if (entity is Directory) {
    await _copyDirectory(entity, Directory(destinationPath),
        onBytes: onBytes,
        totalBytes: totalBytes,
        summary: summary,
        fileSizes: fileSizes,
        relBase: '');
  } else if (entity is File) {
    final knownBytes = fileSizes?[''];
    if (onBytes == null) {
      // `onBytes == null` 的既有契约是 `File.copy`（内核 sendfile，无文件内
      // 进度），这里保持不变；只是不再用 `length()` 取统计值 —— 预扫 map
      // 里已经有大小就直接复用（P5：每文件省一次 stat）。
      debugFileCopyEnter();
      try {
        await entity.copy(destinationPath);
      } finally {
        debugFileCopyLeave();
      }
      final bytes = await _scannedFileSize(entity, knownBytes);
      summary.files++;
      summary.bytes += bytes;
      // 单文件条目的相对路径键是空串（与 `scanEntryForCopy` 同口径）。
      summary.sizes[''] = bytes;
    } else {
      debugFileCopyEnter();
      final int written;
      try {
        written = await copyFileWithProgress(
          entity,
          destinationPath,
          onBytes: onBytes,
          // 126/P5：预扫已知大小 ⇒ 适配层不再 `source.length()`；kernel 分支
          // 会把它当 knownSize 直接复用。
          knownTotal: knownBytes,
        );
      } finally {
        debugFileCopyLeave();
      }
      summary.files++;
      // 统计值是**内核实际写出的字节数**（不是再 stat 一次目标）。
      summary.bytes += written;
      summary.sizes[''] = written;
    }
  } else {
    // 未知类型（软链接、socket 等）不做静默跳过：跳过等于悄悄丢数据。
    throw FileSystemException('不支持的条目类型，无法迁移', entity.path);
  }
}

/// 解析复制阶段单个文件的源大小：优先用预扫结果，缺失时**才**回退一次 stat。
///
/// 迁移主链 `_copyThenCleanUp` 已经用 [scanEntryForCopy] 走过一遍源树，
/// `fileSizes` 里每个文件都有相对路径大小；复制阶段直接查表即可，不应再
/// stat。只有没有预扫的入口（`copyDirectoryContents`、单文件调试）才会走到
/// 回退分支，那条路径会计入 [debugMigrationCopyFileStatCalls] 方便测试区分。
Future<int> _scannedFileSize(File file, int? scannedBytes) async {
  if (scannedBytes != null) {
    return scannedBytes;
  }
  debugMigrationCopyFileStatCalls++;
  return file.length();
}

Future<void> _renameTo(String fromPath, String toPath) async {
  final type = await FileSystemEntity.type(fromPath, followLinks: false);
  if (type == FileSystemEntityType.directory) {
    await retryWindowsRename(() => Directory(fromPath).rename(toPath));
  } else {
    await retryWindowsRename(() => File(fromPath).rename(toPath));
  }
}

/// 清掉上次中断留下的暂存条目：它们不是完整副本，重来一遍即可。
Future<void> _cleanupPartialArtifacts(String targetPath) async {
  final target = Directory(targetPath);
  if (!await target.exists()) {
    return;
  }
  try {
    await for (final entity in target.list(followLinks: false)) {
      if (!isMigrationPartialName(p.basename(entity.path))) {
        continue;
      }
      try {
        await entity.delete(recursive: true);
      } catch (_) {
        // 删不掉就留着，不影响正确性（下次复制同名条目时还会再试一次）。
      }
    }
  } catch (_) {}
}

Future<int> _copyDirectory(
  Directory source,
  Directory target, {
  void Function(int processed, int total)? onBytes,
  int totalBytes = 0,
  required _CopySummary summary,
  Map<String, int>? fileSizes,
  String relBase = '',
}) async {
  await target.create(recursive: true);
  var processed = 0;
  await for (final entity in source.list(followLinks: false)) {
    final name = p.basename(entity.path);
    final destinationPath = p.join(target.path, name);
    if (entity is Directory) {
      final before = processed;
      processed += await _copyDirectory(
        entity,
        Directory(destinationPath),
        totalBytes: totalBytes,
        summary: summary,
        fileSizes: fileSizes,
        relBase: p.join(relBase, name),
        onBytes: onBytes == null
            ? null
            : (p0, t) => onBytes(before + p0, totalBytes),
      );
    } else if (entity is File) {
      // P5：预扫已经给出每个文件的相对路径大小。复制阶段**直接查表**：
      // - `onBytes != null` ⇒ 作为 `knownTotal` 传给适配层，kernel 分支把它
      //   当 `knownSize` 复用，不会再 `source.length()`；
      // - `onBytes == null` ⇒ 仍走 `File.copy` 快路径，但统计值也来自这张表，
      //   不再为 `_CopySummary.bytes` 额外 `entity.length()`。
      final knownBytes = fileSizes?[p.join(relBase, name)];
      final relativePath = p.join(relBase, name);
      if (onBytes == null) {
        // 在飞计数：与快路径同一口径（每个正在复制的文件 +1）。
        debugFileCopyEnter();
        try {
          await entity.copy(destinationPath);
        } finally {
          debugFileCopyLeave();
        }
        final bytes = await _scannedFileSize(entity, knownBytes);
        processed += bytes;
        summary.files++;
        summary.bytes += bytes;
        summary.sizes[relativePath] = bytes;
      } else {
        final before = processed;
        debugFileCopyEnter();
        final int written;
        try {
          written = await copyFileWithProgress(
            entity,
            destinationPath,
            onBytes: (p0, t) => onBytes(before + p0, totalBytes),
            // 126/P5：预扫已知大小 ⇒ 这里不再 stat（TwinTrack 的 FsEntry.size 同款）。
            knownTotal: knownBytes,
          );
        } finally {
          debugFileCopyLeave();
        }
        processed += written;
        summary.files++;
        // 统计值是内核**实际写出**的字节数，不是再 stat 一次目标。
        summary.bytes += written;
        summary.sizes[relativePath] = written;
      }
    } else {
      throw FileSystemException('不支持的条目类型，无法迁移', entity.path);
    }
  }
  return processed;
}

/// 条目总字节：**优先**用 `download.db.size`，缺失时回落到 [_entityBytes]。
///
/// `size` 列语义（095 实测 `download.db`）：**单条目（作品目录）的 MiB 值**，
/// 不是累计值；同一 `directory` 多行时取 max（见 [_readDownloadDirectorySizes]）。
/// 只读 metadata 求条目字节数（不读文件内容）。
///
/// [abort]（079 复查 should 1）只在**预扫**时传入：目录递归里每读一个文件就
/// 问一次，超预算立刻抛 [_ByteScanAborted] 让调用方按"未知"处理。迁移期间的
/// 条目字节统计（`_entityBytes(entry)`）**不传**它 —— 那时已经该搬了，不能
/// 因为预算把字节算成 0（会让单条 ETA/进度失真）。
/// 126 · 复制前的一次性扫描：**总字节 + 每个文件的相对路径大小**。
///
/// 与 [_entityBytes] 的遍历完全一样（一次递归、逐文件 stat），区别是顺便把
/// 每个文件的大小留下来，供复制阶段直接使用 —— 这样 `copyFileWithProgress`
/// 就不必再 `await source.length()`。
///
/// 对齐 TwinTrack：它在扫描阶段生成 `FsEntry.size`，`_write` 里零 stat。
///
/// key 是**相对条目根**的路径（`p.join` 出来的，Windows/Linux 分隔符由
/// `package:path` 统一），空串表示条目本身就是一个文件。
///
/// [abort] 只用于迁移前预扫的 8 秒预算：目录遍历和逐文件 stat 之间都会检查，
/// 超时抛 [_ByteScanAborted]，由调用方把总量置 0（未知）。复制阶段的补扫
/// 不传它，避免把一次真实读取误判成"未知"。
///
/// [dirsOut] 只给「给快路径准备清单」的调用方用：把**相对条目根**的目录路径
/// 收进来（含空目录）。它不产生任何 IO —— 目录实体本来就是 `list()` 已经
/// 给出来的，只是顺手记一笔；没有它，快路径就无法只凭文件清单重建目录树
/// （空目录会整个消失）。
Future<({int bytes, Map<String, int> sizes})> scanEntryForCopy(
  FileSystemEntity entry, {
  bool Function()? abort,
  Set<String>? dirsOut,
  void Function()? onFileScanned,
}) async {
  if (abort != null || isMigrationIoWorker || IOOverrides.current != null) {
    return _scanEntryForCopyHere(
      entry,
      abort: abort,
      dirsOut: dirsOut,
      onFileScanned: onFileScanned,
    );
  }
  if (entry is! File && entry is! Directory) {
    throw FileSystemException('不支持的条目类型，无法迁移', entry.path);
  }
  final nativeType = entry is Directory
      ? Directory(entry.path).runtimeType
      : File(entry.path).runtimeType;
  if (entry.runtimeType != nativeType) {
    return _scanEntryForCopyHere(entry, abort: abort, dirsOut: dirsOut);
  }
  final result = await _scanEntryInBackground(entry.path, entry is Directory);
  dirsOut?.addAll(result.directories);
  return result.scan;
}

Future<({({int bytes, Map<String, int> sizes}) scan, Set<String> directories})>
    _scanEntryInBackground(String path, bool directory) =>
        runMigrationIo(() async {
          final directories = <String>{};
          final scan = await _scanEntryForCopyHere(
            directory ? Directory(path) : File(path),
            dirsOut: directories,
          );
          return (scan: scan, directories: directories);
        });

Future<({int bytes, Map<String, int> sizes})> _scanEntryForCopyHere(
  FileSystemEntity entry, {
  bool Function()? abort,
  Set<String>? dirsOut,
  void Function()? onFileScanned,
}) async {
  final sizes = <String, int>{};
  var total = 0;
  if (entry is File) {
    if (abort?.call() ?? false) throw const _ByteScanAborted();
    final length = entry.statSync().size;
    onFileScanned?.call();
    sizes[''] = length;
    return (bytes: length, sizes: sizes);
  }
  if (entry is Directory) {
    if (isMigrationIoWorker) {
      // TwinTrack lists each directory synchronously. This worker owns the
      // entire metadata pass and does not need per-entry event delivery. Keep
      // budget checks between directories and files; never run this loop on
      // the frame isolate. Hot-cache device A/B showed no throughput advantage
      // over the stream, so this is not a claimed scan-speed improvement.
      final pending = <Directory>[entry];
      while (pending.isNotEmpty) {
        if (abort?.call() ?? false) throw const _ByteScanAborted();
        final directory = pending.removeLast();
        for (final child in directory.listSync(followLinks: false)) {
          if (abort?.call() ?? false) throw const _ByteScanAborted();
          if (child is Directory) {
            dirsOut?.add(p.relative(child.path, from: entry.path));
            pending.add(child);
          } else if (child is File) {
            final length = child.statSync().size;
            onFileScanned?.call();
            sizes[p.relative(child.path, from: entry.path)] = length;
            total += length;
          } else {
            throw FileSystemException(
                child is Link ? '目录内含链接，不能迁移' : '不支持的条目类型，无法迁移', child.path);
          }
        }
      }
      return (bytes: total, sizes: sizes);
    }
    await for (final child in entry.list(recursive: true, followLinks: false)) {
      if (abort?.call() ?? false) throw const _ByteScanAborted();
      if (child is Link) {
        throw FileSystemException('目录内含链接，不能迁移', child.path);
      }
      if (child is Directory) {
        dirsOut?.add(p.relative(child.path, from: entry.path));
        continue;
      }
      if (child is File) {
        if (abort?.call() ?? false) throw const _ByteScanAborted();
        // 129：同步 statSync（理由见 _summarizeDirectory 的注释）。
        final length = child.statSync().size;
        onFileScanned?.call();
        sizes[p.relative(child.path, from: entry.path)] = length;
        total += length;
      } else {
        // 非 File / Directory / Link 的实体（socket / fifo / 以后新增的类型）
        // 没有复制实现：必须**抛错**，不能跳过。
        //
        // 静默跳过 = 清单缺这一项，而缺项时 `complete` 仍为 true ⇒ 收尾按这份
        // 清单算完成项并对源目录 `delete(recursive: true)` ⇒ 目标缺项、源也没了。
        // 口径与 `_copyDirectory` / 快路径 `_scan` 逐字一致（旧路径本来就
        // fail-closed，这条闸不能因为「复用预扫」而消失）。
        throw FileSystemException('不支持的条目类型，无法迁移', child.path);
      }
    }
    return (bytes: total, sizes: sizes);
  }
  throw FileSystemException('不支持的条目类型，无法迁移', entry.path);
}

Future<int> _entityBytes(
  FileSystemEntity entity, {
  bool Function()? abort,
}) async {
  debugMigrationEntityBytesCalls++;
  if (entity is! File && entity is! Directory) return 0;
  if (abort == null && !isMigrationIoWorker && IOOverrides.current == null) {
    return _entityBytesInBackground(entity.path, entity is Directory);
  }
  return _entityBytesHere(entity, abort: abort);
}

Future<int> _entityBytesInBackground(String path, bool directory) =>
    runMigrationIo(
        () => _entityBytesHere(directory ? Directory(path) : File(path)));

Future<int> _entityBytesHere(FileSystemEntity entity,
    {bool Function()? abort}) async {
  try {
    if (entity is File) return await entity.length();
    if (entity is Directory) {
      // 119：先收集文件列表，再**分批并发** stat。
      //
      // 原实现是「遍历到一个文件就串行 `await child.length()`」。
      // 在 sdcardfs 上单次 stat 约 0.2 ms，串行无所谓；
      // 但在 Android 14 的 FUSE 上实测单次 9 ms，5,816 个文件就是 **52 秒**，
      // 而且这只是一次「为了给进度条算总量」的预扫 —— 纯开销。
      //
      // 与 `_summarizeDirectory` 同口径：先收集文件列表，再逐个 `statSync`。
      final fileList = <File>[];
      await for (final child
          in entity.list(recursive: true, followLinks: false)) {
        if (abort != null && abort()) {
          throw const _ByteScanAborted();
        }
        if (child is File) fileList.add(child);
      }
      var total = 0;
      for (final file in fileList) {
        if (abort != null && abort()) {
          throw const _ByteScanAborted();
        }
        // 129：同步 statSync（理由见 _summarizeDirectory 的注释）。
        total += file.statSync().size;
      }
      return total;
    }
  } on _ByteScanAborted {
    rethrow; // 预算中断不能被下面的 `catch (_)` 吞成 0
  } catch (_) {
    // 预扫失败按 0 计；不阻断迁移。
  }
  return 0;
}

Future<bool> _exists(String path) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  return type != FileSystemEntityType.notFound;
}

/// 源实体与目标实体是否**类型一致且内容匹配**（078 §P0-2）。
///
/// ## 为什么不能只看"存在"
///
/// 历史版本/外部工具可能留下**非 staging 的半写目标**（目标目录少几个文件、
/// 文件长度不对）。旧的 `_exists` 把它当成"已经搬好了"，随后清理阶段删掉
/// 唯一完整的源副本 —— 那是真的丢数据。
///
/// ## 判据强度（与 M1 对齐，不引入全量 hash）
///
/// - 目标名带 [kDownloadMigrationPartialSuffix]：一律 `false`（staging 残留
///   不是完整副本）；
/// - 类型必须相同；源/目标任一 `notFound`/`link` → `false`，**不抛**；
/// - 文件：`File.length` 相等（size 预筛档，见 075 §9.1）；
/// - 目录：递归"文件数 + 总字节 + **逐文件大小**"都相等（129 复查 must-fix 1：
///   只比文件数+总数时，目标里一长一短可以互相抵消，续跑会跳过残次副本）；
///   空目录按 0/0；目录内含链接 → `false`；
/// - **读不到/异常一律 `false`**：让调用方走"隔离后重搬"，而不是留一条永久失败。
///
/// ⚠️ 已知取舍：同大小但内容损坏、**大小完全相同而名字不同**的目录仍会被判
/// "匹配"而跳过（不引入全量 hash）。这与 M1 的取舍一致（078 R-P0-2b）。
///
/// 092 步骤 2：计时归入 `verify` 段（与 [_verifyCopied] 同一口径：都是"核对
/// 目标是否真的到位"的递归 stat，分开算会让同一类开销落在两个名字下）。
/// 它也在续跑时决定"跳过还是重搬"，与 copy 段的重叠关系见
/// [DownloadMigrationTimingProbe]。
Future<bool> _entityMatches(
  FileSystemEntity source,
  String destinationPath, {
  /// 判等成立时回填源侧文件数（判等内部本来就要统计，零额外 IO）。
  ///
  /// 只有"匹配 ⇒ 跳过"的分支需要它：跳过的条目同样要按文件数计入进度。
  void Function(int files)? onSourceFiles,
}) {
  return _timedBy(
    downloadMigrationTimingProbe.recordVerify,
    () => _entityMatchesUnmeasured(
      source,
      destinationPath,
      onSourceFiles: onSourceFiles,
    ),
  );
}

Future<bool> _entityMatchesUnmeasured(
  FileSystemEntity source,
  String destinationPath, {
  void Function(int files)? onSourceFiles,
}) async {
  if (source.path.isEmpty || destinationPath.isEmpty) {
    return false;
  }
  try {
    if (isMigrationPartialName(p.basename(destinationPath))) {
      return false;
    }
    final sourceType =
        await FileSystemEntity.type(source.path, followLinks: false);
    final targetType =
        await FileSystemEntity.type(destinationPath, followLinks: false);
    if (sourceType == FileSystemEntityType.notFound ||
        targetType == FileSystemEntityType.notFound ||
        sourceType == FileSystemEntityType.link ||
        targetType == FileSystemEntityType.link ||
        sourceType != targetType) {
      return false;
    }
    if (sourceType == FileSystemEntityType.file) {
      // 注意：`destinationPath` 是 String，不能直接 `.length()` 当字节数。
      final matches = await File(source.path).length() ==
          await File(destinationPath).length();
      if (matches) onSourceFiles?.call(1);
      return matches;
    }
    if (sourceType == FileSystemEntityType.directory) {
      final sourceSummary = await _summarizeDirectory(source.path);
      final targetSummary = await _summarizeDirectory(destinationPath);
      // 必须逐文件比：只比「文件数 + 总字节」时，目标里一个文件短、另一个
      // 文件长（或换成另一组同名不同大小的文件）会凑出相同的总数，续跑就会
      // 跳过这条目并在清理阶段删源 —— 目标其实是残次副本。
      final matches = sourceSummary.files == targetSummary.files &&
          sourceSummary.bytes == targetSummary.bytes &&
          _sameFileSizes(sourceSummary.sizes, targetSummary.sizes) &&
          _sameDirectories(
              sourceSummary.directories, targetSummary.directories);
      if (matches) onSourceFiles?.call(sourceSummary.files);
      return matches;
    }
    return false;
  } catch (_) {
    return false;
  }
}

/// 目录的快照：文件数 + 总字节 + **逐文件大小**（相对 [path] 的路径 -> size）。
///
/// 逐文件 map 是唯一能发现「单文件短写被另一个文件变长抵消」的判据：
/// 文件数相同、总字节相同都可能掩盖一长一短，删源前必须逐文件比。
typedef _DirSummary = ({
  int files,
  int bytes,
  Map<String, int> sizes,
  Set<String> directories,
});

/// 目录的"文件数 + 总字节 + 逐文件大小"。
///
/// 读不到（目录不可读 / 条目 stat 失败 / 含链接）**一律向上抛**，由
/// [_entityMatches] 折成 `false`、由 [_verifyCopied] 折成 `ok = false`。
/// 绝不把 stat 失败当 0 字节：源与目标同时读不到时，旧实现会凑出
/// 「文件数相同、字节都为 0」⇒ 误判一致 ⇒ 删源丢数据。
Future<_DirSummary> _summarizeDirectory(String path) async {
  debugMigrationDirectorySummaryProbe?.call(path);
  if (debugMigrationFileSizeProbe != null) return _summarizeDirectoryHere(path);
  return runMigrationIo(() => _summarizeDirectoryHere(path));
}

Future<_DirSummary> _summarizeDirectoryHere(String path) async {
  final root = p.normalize(path);
  // 先收集文件列表（一次目录遍历），再逐个同步 stat。
  //
  // 原实现是「遍历到的每个文件串行 await length()」：FUSE 上单次 9 ms，
  // 5816 文件就是 50 s+。收集后改用 `statSync`，避开每次异步调用过 IO
  // 线程池的往返；同时保留"链接一律报错、不静默跳过"的原有语义。
  final fileList = <File>[];
  final directories = <String>{};
  await for (final entity
      in Directory(root).list(recursive: true, followLinks: false)) {
    if (entity is Link) {
      throw FileSystemException('目录内含链接，不能判等', entity.path);
    }
    if (entity is File) {
      fileList.add(entity);
    } else if (entity is Directory) {
      directories.add(p.relative(entity.path, from: root));
    }
  }
  // 129：**同步** `statSync()`，不要 `await length()`。
  //
  // 真机实测（主力机 / Android 14 / FUSE）：
  // - shell `stat` 全树 5,542 个文件 = 1.2 s ⇒ **0.22 ms/个**
  // - Dart `await file.length()` = **6.7 ms/个**（verify 累加 152 s ÷ 约 2.3 万次）
  //
  // 差 30 倍不是内核慢，是**每次异步调用都要过一次 IO 线程池往返**。
  // `statSync` 直接走同步系统调用，没有 Future/消息开销。
  // 整个循环在后台 isolate：单次短 syscall 累积后仍会阻塞 UI，不能在主线程跑。
  //
  // 129 复查（must-fix）：**不要再 catch**。stat 失败意味着"这一份快照不可信"，
  // 继续按 0 累加会让两份都读不到的快照看起来完全相等。
  var bytes = 0;
  final sizes = <String, int>{};
  for (final file in fileList) {
    final size = _statFileSize(file);
    bytes += size;
    sizes[p.relative(file.path, from: root)] = size;
  }
  return (
    files: fileList.length,
    bytes: bytes,
    sizes: sizes,
    directories: directories,
  );
}

bool _sameDirectories(Set<String> a, Set<String> b) =>
    a.length == b.length && a.containsAll(b);

/// 单文件大小取样：默认 `statSync`，测试可注入（`null` = 真 stat）。
///
/// 注入点的唯一用途是构造「stat 抛错」：这条路径必须 fail closed（向上抛），
/// 在真实文件系统上很难稳定制造 EACCES/EBADF。
@visibleForTesting
int Function(String path)? debugMigrationFileSizeProbe;

int _statFileSize(File file) {
  final probe = debugMigrationFileSizeProbe;
  if (probe != null) {
    return probe(file.path);
  }
  return file.statSync().size;
}

/// 两份「相对路径 -> 字节数」是否**完全一致**：无新增、无删除、逐文件等长。
bool _sameFileSizes(Map<String, int> a, Map<String, int> b) {
  if (a.length != b.length) {
    return false;
  }
  for (final entry in a.entries) {
    if (b[entry.key] != entry.value) {
      return false;
    }
  }
  return true;
}

/// 隔离冲突命名用的时钟（测试固定毫秒，断言 `_2` 递增）。
@visibleForTesting
DateTime Function() debugMigrationConflictClock = DateTime.now;

/// 把"存在但不匹配"的目标改名隔离成 `to.conflict_<millis>`（078 §P0-2）。
///
/// 隔离是**保守选项**：宁可留一份 `*.conflict_*` 让用户自己判断，也**不**
/// 静默删掉用户已有的同名作品、更不做 merge-copy（目录 merge 会让旧残留文件
/// 永远删不掉，`_entityMatches` 会永远不匹配、每次重跑都重搬）。
///
/// 顺序固定为"隔离旧目标 → 复制到 staging → rename 发布"：若在隔离后崩溃，
/// 下次运行看到的是"源在、目标不在"的普通搬运路径，不会进死循环；反之若先
/// `delete` 再复制，就丢了唯一副本。
///
/// 照 M1 `pixiv_download_migration.dart` 的同名函数在本文件内重写 —— 那边是
/// 私有函数，不能 import，也不能改成公开（会动 066 交付文件的公开面）。
Future<String> _isolateConflict(String destinationPath) async {
  final stamp = debugMigrationConflictClock().millisecondsSinceEpoch;
  var conflict = '$destinationPath.conflict_$stamp';
  for (var i = 2;
      await FileSystemEntity.type(conflict, followLinks: false) !=
          FileSystemEntityType.notFound;
      i++) {
    conflict = '$destinationPath.conflict_${stamp}_$i';
  }
  final type = await FileSystemEntity.type(destinationPath, followLinks: false);
  if (type == FileSystemEntityType.directory) {
    await retryWindowsRename(() => Directory(destinationPath).rename(conflict));
  } else if (type == FileSystemEntityType.file) {
    await retryWindowsRename(() => File(destinationPath).rename(conflict));
  } else {
    throw FileSystemException('目标类型无法隔离，已跳过该条目', destinationPath);
  }
  return conflict;
}

/// 测试探针：每次 `_summarizeDirectory` 开始时报告路径。
///
/// 129 复查后 verify **一定**会重走源树（must-fix 1），所以这条探针现在的
/// 用途是断言「哪些路径被统计、各几次」——例如 `cleanupEntries` 回退路径里
/// `_entityMatches` + `_verifyCopied` 各统计一次源与目标。生产代码为 null，
/// 零副作用。
@visibleForTesting
void Function(String path)? debugMigrationDirectorySummaryProbe;

/// 测试用：直接执行一次 `_copyEntity`，返回它累计的文件数/字节数。
///
/// [chunked] 为 true 时走带 `onBytes` 的分块复制路径；否则走 `File.copy`
/// 快路径。只暴露统计，不改变生产调用链。
///
/// [fileSizes] 与生产调用方同形（相对路径 -> 源大小）。给出后复制阶段不再
/// stat；用于断言「onBytes == null 也不多做一次 length」。
///
/// [sizes] 是 129 复查新增的**逐文件写出字节**（相对条目根路径 -> 实际写出
/// 字节数），用来断言短写/漏写在 `_CopySummary` 里可见。
@visibleForTesting
Future<({int files, int bytes, Map<String, int> sizes})> debugCopyEntitySummary(
  FileSystemEntity entity,
  String destinationPath, {
  bool chunked = false,
  Map<String, int>? fileSizes,
}) async {
  final summary = await _copyEntityHere(
    entity,
    destinationPath,
    onBytes: chunked ? (_, __) {} : null,
    fileSizes: fileSizes,
  );
  return (
    files: summary.files,
    bytes: summary.bytes,
    sizes: Map<String, int>.unmodifiable(summary.sizes),
  );
}

/// 测试注入：让指定 basename 的条目**搬移/复制必失败**（078 §P0-1 的失败注入）。
///
/// 为什么要这个 seam：真实文件系统上"让复制稳定失败"只能靠权限/占用句柄，
/// 而 Windows 与 Linux 的行为不一致（Linux 允许删被打开的文件）。没有它，
/// "失败项持久化"这条最关键的路径就只能靠人工验证。
///
/// 覆盖三条条目级路径：`_moveEntryByEntry`（搬移）、`_copyThenCleanUp`（复制）、
/// `copyDirectoryContents`（只复制）。
///
/// 生产代码永远不写它 —— 为 null 时行为与改动前完全一致。
@visibleForTesting
bool Function(String name)? debugMigrationEntryFails;

/// 082 测试注入：正式名发布之后立刻回调（`_copyEntity` 末尾）。
///
/// 用来构造「复制返回成功、目标却丢了内容」的真实场景（空壳 / 少文件）——
/// 没有它就只能靠平台相关的句柄技巧，且无法在 Windows 上复现。
///
/// 生产代码永远不写它 —— 为 null 时行为与改动前完全一致。
@visibleForTesting
Future<void> Function(String destinationPath)? debugMigrationAfterCopyPublish;

/// 测试用：暴露 `_entityMatches`（生产代码不要读它）。
@visibleForTesting
Future<bool> debugDownloadEntityMatches(String from, String to) =>
    _entityMatches(
        FileSystemEntity.typeSync(from, followLinks: false) ==
                FileSystemEntityType.directory
            ? Directory(from)
            : File(from),
        to);

Future<FileSystemEntity?> _entityAt(String path) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  return switch (type) {
    FileSystemEntityType.directory => Directory(path),
    FileSystemEntityType.file => File(path),
    FileSystemEntityType.link => Link(path),
    _ => null,
  };
}

/// 日志用的根标记（080 R6）：只出目录 basename，绝不出完整用户路径。
///
/// 空路径 / 根目录没有可辨识的 basename，用固定占位符，避免把 `/` 或空串
/// 原样写进日志后被误读成"路径丢了"。
String _logRootLabel(String path) => downloadRootLogLabel(path);

/// 日志里表示的下载根：**最后两段**路径，例如 `/storage/.../1/pica/picakeep/p`
/// → `picakeep/p`。
///
/// 为什么不是 basename（088 收官修复）：真机日志里同一轮同时出现过
/// `fromRoot=p toRoot=test2` 与 `fromRoot=test2 toRoot=p`，而 `_migtest/p`、
/// `test/p`、`1/pica/p` 都叫 `p` —— 只看 basename 根本判不出是哪两个根，
/// 排查方向直接被带偏（事故复盘时误以为是目标根被搬了两遍）。
///
/// 为什么不是完整路径：日志会随反馈导出，整条共享存储路径会带出用户名/设备
/// 目录结构。两段足够区分同名不同父，又不会暴露完整位置。
String downloadRootLogLabel(String path) {
  final normalized = _normalize(path);
  if (normalized.isEmpty) {
    return '<empty>';
  }
  final segments = normalized.split('/').where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) {
    return '<root>';
  }
  final tail = segments.length >= 2
      ? segments.sublist(segments.length - 2).join('/')
      : segments.single;
  if (tail.isEmpty || tail == '.' || tail == '..') {
    return '<root>';
  }
  return tail;
}

/// 去掉尾部斜杠（根目录除外），便于比较与拼接。
String _normalize(String path) {
  var normalized = path.trim().replaceAll('\\', '/');
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}

/// [child] 是否位于 [parent] 内部（不含自身）。
bool _isInside(String child, String parent) {
  if (parent == '/') {
    return child != '/';
  }
  return child.startsWith('$parent/');
}

/// 源与目标路径**结构上不合法**：相等，或源位于目标内部。
///
/// 只给"写目标之前的那次空间预检"用：这两种配置会被 [migrateDownloadEntries]
/// 直接拒绝（"源目录不能位于目标目录内部" / 空操作），预检不该抢先给出一条
/// 空间不足的结论 —— 那会把真正的原因盖住。
///
/// **不含**"目标在源内部"：那是真机实证支持、且必须继续支持的配置
/// （源 `/storage/emulated/0/1/pica`、目标 `.../pica/picakeep/download`），
/// 预检量源字节时会排除目标子树（见 [_measureSourceBytesForCopy]）。
bool downloadMigrationSourceInsideTarget({
  required String from,
  required String to,
}) {
  final sourcePath = _normalize(from);
  final targetPath = _normalize(to);
  if (sourcePath.isEmpty || targetPath.isEmpty) {
    return true;
  }
  return sourcePath == targetPath || _isInside(sourcePath, targetPath);
}

/// [entryPath] 是否位于「通往 [targetPath] 的路径上」（含 [targetPath] 自身）。
///
/// 用于**目标目录在源目录内部**的配置（真机实证：
/// 源 `/storage/emulated/0/1/pica`、目标 `/storage/emulated/0/1/pica/picakeep/download`）：
/// 遍历源目录时必须跳过这一条路径，否则会把目标目录自己当成一个待搬条目
/// 搬进目标里，形成自嵌套（复制模式下更是无限递归）。
///
/// 例：`entryPath=/a/picakeep`、`targetPath=/a/picakeep/download` → true。
bool _isOnPathToTarget(String entryPath, String targetPath) {
  final entry = _normalize(entryPath);
  final target = _normalize(targetPath);
  if (entry.isEmpty || target.isEmpty) {
    return false;
  }
  if (entry == target) {
    return true;
  }
  return target.startsWith('$entry/');
}

/// 条目的类型标签（080 P1 的 `entityType`）。
String _entityTypeLabel(FileSystemEntity entity) {
  if (entity is Directory) return 'directory';
  if (entity is File) return 'file';
  return 'other';
}

String _describe(Object error) {
  if (error is FileSystemException) {
    final message = error.message.trim();
    final path = error.path?.trim() ?? '';
    if (path.isEmpty) {
      return message;
    }
    return '$message ($path)';
  }
  return error.toString();
}
