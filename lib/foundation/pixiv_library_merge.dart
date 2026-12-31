/// Pixiv 下载根合并（合并到已有 Pixiv 库）的高层编排（计划 126 §5–§11）。
///
/// 本文件只负责编排与状态机：模型/内容判定用 A 的 `pixiv_library_merge_models.dart`
/// 等文件，journal/report/manifests 与目标登记/源清理的 SQLite 原语用 B 的
/// `pixiv_library_merge_store.dart`，闸门/租约/切根用 C 的 gate/locations，
/// 历史重映射用 E 的 `pixiv_library_merge_history.dart`，封面/队列/写入口用 G 的
/// 适配。这里不重复实现它们的判据；也不改它们的文件。
///
/// 安全边界（摘要）：
/// * `preflightPixivLibraryMerge` 只读：不建目录/DB/journal/settings，不写探针，
///   不调用 `PixivLibrary.initialize/openDownloads/effectivePixivDownloadRoot`
///   （前者会写、后者读真实 appdata 且遵循 `App.dataPath`）。
/// * 开始/恢复必须持 gate lease（hold）；目标侧写入前先持久化 journal 与
///   `targetWritesStarted=true`，之后不再有“放弃”窗口，失败不回滚已成功项。
/// * 文件形态发布绝不 rename 覆盖：先 `File.create(exclusive:true)` 再写/读回校验；
///   `publishClaimed` 后 final 写入/读回失败 = `failed/publishIncomplete`，不自动
///   重写/删除/覆盖，须人工处理后再显式恢复。
/// * 全部 move 项成功、无 failed/unprocessed、history 提交成功且全部成功项封面
///   已读回后，才切根；切根后先登记 alias 再释放历史写屏障。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';

import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/download_root.dart'
    show effectiveConfiguredDownloadRoot;
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart'
    show pixivDownloadDirSettingIndex;
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart'
    show applyPixivMergeRootCutover, PixivMergeRootCutoverResult;
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:picakeep/foundation/pixiv_library_merge_history.dart';
import 'package:picakeep/foundation/pixiv_library_merge_history_barrier.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_space.dart';
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';
import 'package:picakeep/foundation/pixiv_library_merge_worker.dart';
import 'package:picakeep/foundation/windows_rename_retry.dart';

// ---------------------------------------------------------------------------
// 公开结果 / 异常 / 测试 hook
// ---------------------------------------------------------------------------

/// 封面登记注入（测试用）：默认调用 G 的 `registerDownloadedCoverForMerge`。
typedef PixivLibraryMergeCoverRegistrar = Future<LocalCoverRegistrationResult>
    Function(
  DownloadedItem item, {
  required String rootPath,
  required String directory,
});

/// 预检/启动/恢复的注入点。生产不传：读真实 `App.dataPath`/`appdata`/管理器；
/// 测试用临时路径 + 本类字段避免触碰真实用户数据。字段全部可选。
class PixivLibraryMergeOptions {
  const PixivLibraryMergeOptions({
    this.dataPath,
    this.readConfiguredPixivRoot,
    this.readConfiguredDownloadRoot,
    this.ordinaryDownloadRoots,
    this.historyDataRoots,
    this.spaceProbe,
    this.applySettings,
    this.coverRegistrar,
    this.downloadTasks,
    this.downloadMigrationLocked,
    this.migrationTaskRunning,
    this.migrationTaskKind,
    this.appVersion,
  });

  /// journal/report/locations/local_trash/queue 的数据目录；默认 `App.dataPath`。
  final String? dataPath;

  /// 以下两个默认读 `appdata.settings[146]` / `appdata.settings[22]`。
  final String Function()? readConfiguredPixivRoot;
  final String Function()? readConfiguredDownloadRoot;

  /// 普通下载根集合（空时按 settings[22] + `<dataPath>/download` 计算）。
  final List<String>? ordinaryDownloadRoots;

  /// 历史库受管根（默认 `getManagedDataRoots()`；测试传 `[dataPath]`）。
  final List<String>? historyDataRoots;
  final PixivMergeSpaceProbe? spaceProbe;

  /// 切根写 settings[146] 的回调。默认通过设置协调器在持久化成功后发布。
  final FutureOr<void> Function(String targetRoot)? applySettings;

  /// 严格封面登记注入；默认 G 的实现。
  final PixivLibraryMergeCoverRegistrar? coverRegistrar;

  /// 相关下载任务快照（预检根级阻塞用）；空时读 `OnlineDownloadManager.instance.tasks`。
  final List<PixivLibraryMergeTaskSnapshot>? downloadTasks;

  /// 空时读 `OnlineDownloadManager.instance.isDownloadMigrationLocked`。
  final bool? downloadMigrationLocked;

  /// 空时读 `MigrationTaskController.instance.isRunning`。
  final bool? migrationTaskRunning;
  final String? migrationTaskKind;

  /// 写进报告 `appVersion`（空时取 PackageInfo，读失败为 unknown）。
  final String? appVersion;
}

/// 预检根级阻塞检查用的只读任务快照（不接触管理器单例）。
class PixivLibraryMergeTaskSnapshot {
  const PixivLibraryMergeTaskSnapshot({
    required this.title,
    this.sourceKey = '',
    this.state = 'active',
    this.completed = false,
    this.chapterRoot,
    this.pixivTarget,
  });

  final String title;
  final String sourceKey;
  final String state;
  final bool completed;
  final String? chapterRoot;
  final Map<String, String>? pixivTarget;
}

/// 只读预检结果。`plan` 与 `plan.items/folders/retainedItems/summary` 是同一来源。
class PixivLibraryMergePreflight {
  const PixivLibraryMergePreflight({
    required this.plan,
    this.space,
    this.warnings = const <String>[],
  });

  final MergePlan plan;
  final MergeSpaceEstimate? space;
  final List<String> warnings;

  MergePlan get planDraft => plan;
  List<MergeItemPlan> get items => plan.items;
  List<MergeFolderPlan> get folders => plan.folders;
  List<MergeRetainedItem> get retainedItems => plan.retainedItems;
  MergeRetainedCounts get retainedCounts => plan.retainedCounts;
  MergeSummary get summary => plan.summary;
  List<MergeBlocker> get blockers => plan.blockers;
  String get fingerprint => plan.fingerprint;
  String get sourceRoot => plan.sourceRoot;
  String get targetRoot => plan.targetRoot;
  String get sourceLibraryId => plan.sourceLibraryId;
  String get targetLibraryId => plan.targetLibraryId;
  bool get canStart => plan.blockers.isEmpty;
  bool get hasBlockers => plan.blockers.isNotEmpty;
}

/// 一次合并的结果（`start`/`resume` 的返回；报告仍是持久事实源）。
class PixivLibraryMergeResult {
  const PixivLibraryMergeResult({
    this.mergeId,
    this.success = false,
    this.noop = false,
    this.stopped = false,
    this.partial = false,
    this.report,
    this.error,
  });

  factory PixivLibraryMergeResult.noopResult() =>
      const PixivLibraryMergeResult(noop: true, error: '没有未完成的 Pixiv 库合并');

  final String? mergeId;
  final bool success;
  final bool noop;
  final bool stopped;
  final bool partial;
  final MergeReport? report;
  final String? error;
}

/// 预检不通过（有 blockers）时 `startPixivLibraryMerge` 抛出；UI 可显示 `blockers`。
class PixivLibraryMergePreflightException implements Exception {
  PixivLibraryMergePreflightException(this.blockers)
      : message = blockers.isEmpty
            ? 'Pixiv 库合并预检未通过'
            : 'Pixiv 库合并预检未通过：${blockers.first.message}';

  final List<MergeBlocker> blockers;
  final String message;

  @override
  String toString() => 'PixivLibraryMergePreflightException: $message';
}

/// 测试 hook 抛出的“崩溃”信号：模拟进程被杀，保留 journal 现场；不按失败项处理。
class PixivLibraryMergeSimulatedCrash implements Exception {
  const PixivLibraryMergeSimulatedCrash([this.stage = '']);

  final String stage;

  @override
  String toString() => 'PixivLibraryMergeSimulatedCrash($stage)';
}

/// 仅测试：在关键持久化/副作用点后调用（同步抛错即模拟崩溃）。生产为 null。
@visibleForTesting
void Function(String stage)? debugPixivLibraryMergeStageHook;

void _hook(String stage) {
  final hook = debugPixivLibraryMergeStageHook;
  if (hook != null) hook(stage);
}

void _log(String message, {LogLevel level = LogLevel.info}) {
  try {
    LogManager.addLog(level, 'PixivLibraryMerge', message);
  } catch (_) {
    // 日志失败不影响数据安全路径。
  }
}

// ---------------------------------------------------------------------------
// 小工具：路径 / 原因 / JSON
// ---------------------------------------------------------------------------

String _norm(String path) => p.normalize(p.absolute(path));

String? _tryReal(String path) {
  try {
    return _norm(File(_norm(path)).resolveSymbolicLinksSync());
  } catch (_) {
    return null;
  }
}

bool _samePath(String a, String b) => p.equals(_norm(a), _norm(b));

bool _sameOrInside(String parent, String child) {
  final parentNorm = _norm(parent);
  final childNorm = _norm(child);
  return p.equals(parentNorm, childNorm) || p.isWithin(parentNorm, childNorm);
}

/// 路径相等：先规范比较，再真实路径比较（不能解析时只用词法）。
bool _sameLocation(String a, String b) {
  if (_samePath(a, b)) return true;
  final ra = _tryReal(a);
  final rb = _tryReal(b);
  return ra != null && rb != null && p.equals(ra, rb);
}

/// 是否位于/等于任一根（含词法/真实路径；用于任务相关性/回收站引用）。
bool _isWithinAnyRoot(String path, Iterable<String> roots) {
  final candidate = _norm(path);
  for (final root in roots) {
    if (root.trim().isEmpty) continue;
    if (_sameOrInside(root, candidate) || _sameOrInside(candidate, root)) {
      return true;
    }
    final realRoot = _tryReal(root);
    final realCandidate = _tryReal(candidate);
    if (realRoot != null &&
        realCandidate != null &&
        (p.equals(realRoot, realCandidate) ||
            p.isWithin(realRoot, realCandidate) ||
            p.isWithin(realCandidate, realRoot))) {
      return true;
    }
  }
  return false;
}

bool _isContainedStrict(String root, String child) {
  final rootNorm = _norm(root);
  final childNorm = _norm(child);
  return p.isWithin(rootNorm, childNorm);
}

String _sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

String _uuid() => const Uuid().v4();

int _nowMs() => DateTime.now().millisecondsSinceEpoch;

// ---------------------------------------------------------------------------
// 只读 locations 快照（不调用 locations 的全局读写，避免依赖 App.dataPath）
// ---------------------------------------------------------------------------

class _LocationsSnapshot {
  const _LocationsSnapshot({
    required this.roots,
    required this.redirects,
    required this.residualRoots,
  });

  final List<String> roots;
  final Map<String, String> redirects;
  final List<String> residualRoots;

  static const empty = _LocationsSnapshot(
    roots: <String>[],
    redirects: <String, String>{},
    residualRoots: <String>[],
  );

  Map<String, Object?> toJson() => <String, Object?>{
        'roots': roots,
        'redirects': redirects,
        'residualRoots': residualRoots,
      };

  factory _LocationsSnapshot.fromJson(Map<String, Object?> json) {
    final rootsRaw = json['roots'];
    final redirectsRaw = json['redirects'];
    final residualRaw = json['residualRoots'];
    return _LocationsSnapshot(
      roots: <String>[
        if (rootsRaw is List)
          for (final e in rootsRaw)
            if (e is String) e,
      ],
      redirects: <String, String>{
        if (redirectsRaw is Map)
          for (final e in redirectsRaw.entries)
            if (e.key is String && e.value is String) e.key as String: e.value as String,
      },
      residualRoots: <String>[
        if (residualRaw is List)
          for (final e in residualRaw)
            if (e is String) e,
      ],
    );
  }
}

class _LocationsCorrupt implements Exception {
  const _LocationsCorrupt(this.message);
  final String message;
}

_LocationsSnapshot _readLocationsSnapshot(String dataPath) {
  final file = File(p.join(dataPath, 'pixiv_library_locations.json'));
  if (!file.existsSync()) return _LocationsSnapshot.empty;
  try {
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map) {
      throw const _LocationsCorrupt('pixiv_library_locations.json 顶层不是对象');
    }
    final map = <String, Object?>{
      for (final entry in decoded.entries) entry.key.toString(): entry.value,
    };
    final rootsRaw = map['roots'];
    final redirectsRaw = map['redirects'];
    if (rootsRaw is! List || rootsRaw.any((e) => e is! String)) {
      throw const _LocationsCorrupt('locations.roots 不是字符串数组');
    }
    if (redirectsRaw is! Map ||
        redirectsRaw.entries
            .any((e) => e.key is! String || e.value is! String)) {
      throw const _LocationsCorrupt('locations.redirects 不是字符串对象');
    }
    final residualRaw = map['residualRoots'];
    if (residualRaw != null &&
        (residualRaw is! List || residualRaw.any((e) => e is! String))) {
      throw const _LocationsCorrupt('locations.residualRoots 不是字符串数组');
    }
    return _LocationsSnapshot.fromJson(map);
  } on _LocationsCorrupt {
    rethrow;
  } catch (error) {
    throw _LocationsCorrupt('读取 pixiv_library_locations.json 失败：$error');
  }
}

/// 沿 redirects 链解析（带 visited 环保护；与 locations 的解析口径一致，但用本
/// 次 dataPath 快照，不读 App.dataPath）。已规范化绝对路径。
String _resolveWithRedirects(Map<String, String> redirects, String path) {
  final normalized = <String, String>{
    for (final entry in redirects.entries) _norm(entry.key): entry.value,
  };
  var current = _norm(path);
  final seen = <String>{current};
  while (true) {
    String? next;
    for (final entry in normalized.entries) {
      if (p.equals(entry.key, current)) {
        next = entry.value;
        break;
      }
    }
    if (next == null) return current;
    final nextNorm = _norm(next);
    if (!seen.add(nextNorm)) return nextNorm; // 环：返回环上位置，调用方判定不等。
    current = nextNorm;
  }
}

// ---------------------------------------------------------------------------
// 注入环境
// ---------------------------------------------------------------------------

class _MergeEnv {
  _MergeEnv(this.options)
      : dataPath = _norm(options.dataPath ?? App.dataPath);

  final PixivLibraryMergeOptions options;
  final String dataPath;

  MergeJournalStore get store => MergeJournalStore.forDataPath(dataPath);

  String get configuredPixivRoot {
    final override = options.readConfiguredPixivRoot;
    if (override != null) return override().trim();
    return appdata.settings[pixivDownloadDirSettingIndex].trim();
  }

  String get configuredDownloadRoot {
    final override = options.readConfiguredDownloadRoot;
    if (override != null) return override().trim();
    return appdata.settings[22].trim();
  }

  List<String> ordinaryDownloadRoots() {
    final explicit = options.ordinaryDownloadRoots;
    if (explicit != null) return explicit.map(_norm).toList();
    final roots = <String>{_norm(p.join(dataPath, 'download'))};
    final configured = effectiveConfiguredDownloadRoot(configuredDownloadRoot);
    if (configured.trim().isNotEmpty) roots.add(_norm(configured));
    return roots.toList();
  }

  String get defaultPixivRoot => _norm(p.join(dataPath, 'download_pixiv'));
}

// ---------------------------------------------------------------------------
// 路径安全（§5.3）：公开只读校验 + blockers
// ---------------------------------------------------------------------------

MergeBlocker _blocker(String code, String message,
        {List<String> paths = const <String>[], String? detail}) =>
    MergeBlocker(code: code, message: message, paths: paths, detail: detail);

/// 只读路径安全校验（计划 §5.3）。返回 blockers（空 = 通过）；不写盘、不读设置
/// 以外的全局状态。`dataPath` 默认 `App.dataPath`；`ordinaryDownloadRoots`
/// 默认 = `<dataPath>/download` + 生效的 settings[22]（普通下载根）。
List<MergeBlocker> validatePixivMergeRoots({
  required String from,
  required String to,
  String? dataPath,
  List<String>? ordinaryDownloadRoots,
}) {
  final out = <MergeBlocker>[];
  final d = _norm(dataPath ?? App.dataPath);
  final dRealOrNull = _tryReal(d);
  final dReal = dRealOrNull ?? d;
  final defaultPixivLexical = _norm(p.join(d, 'download_pixiv'));
  final defaultPixivCanonical = dRealOrNull == null
      ? null
      : _norm(p.join(dRealOrNull, 'download_pixiv'));

  String? validateOne(String label, String raw, {required bool isSource}) {
    if (raw.trim().isEmpty) {
      out.add(_blocker('pathEmpty', '$label 路径为空', paths: <String>[raw]));
      return null;
    }
    if (raw.contains('\x00')) {
      out.add(_blocker('pathInvalid', '$label 路径包含 NUL 字符', paths: <String>[raw]));
      return null;
    }
    if (!p.isAbsolute(raw)) {
      out.add(_blocker('pathNotAbsolute', '$label 必须是绝对路径：$raw', paths: <String>[raw]));
      return null;
    }
    final norm = _norm(raw);
    FileSystemEntityType type;
    try {
      type = FileSystemEntity.typeSync(norm, followLinks: false);
    } catch (error) {
      out.add(_blocker('pathUnreadable', '$label 无法检查：$norm（$error）',
          paths: <String>[norm]));
      return null;
    }
    if (type == FileSystemEntityType.link) {
      out.add(_blocker('rootIsLink', '$label 本身是符号链接/联接，拒绝：$norm',
          paths: <String>[norm]));
      return null;
    }
    if (type == FileSystemEntityType.notFound) {
      out.add(_blocker('rootMissing', '$label 不存在：$norm', paths: <String>[norm]));
      return null;
    }
    if (type != FileSystemEntityType.directory) {
      out.add(_blocker('rootNotDirectory', '$label 不是目录：$norm',
          paths: <String>[norm]));
      return null;
    }
    // Android 的 App.dataPath 词法前缀（如 /data/user/0）是系统级别名，
    // 默认 Pixiv 源根 <D>/download_pixiv 必须能通过；严格规则保持：
    // 仅 source、仅当输入 == 词法或 canonical 默认根、且真实路径精确等于
    // canonicalDefault 时，才允许“D 的祖先或 D 本身”的链接段。
    final resolved = _tryReal(norm);
    final defaultSourceAliasAllowed = isSource &&
        dRealOrNull != null &&
        defaultPixivCanonical != null &&
        resolved != null &&
        p.equals(resolved, defaultPixivCanonical) &&
        (p.equals(norm, defaultPixivLexical) ||
            p.equals(norm, defaultPixivCanonical));
    // 从文件系统根开始逐段检查：默认源根的例外只允许 D 祖先链/D 本身；
    // D 之下（download_pixiv 自身）或自定义路径/目标的任何链接都拒绝。
    final root = p.rootPrefix(norm);
    final remainder = norm.substring(root.length);
    var current = root;
    for (final segment in remainder.split(RegExp(r'[\\/]'))) {
      if (segment.isEmpty) continue;
      current = p.join(current, segment);
      FileSystemEntityType segType;
      try {
        segType = FileSystemEntity.typeSync(current, followLinks: false);
      } catch (error) {
        out.add(_blocker('pathUnreadable', '$label 路径段不可检查：$current（$error）',
            paths: <String>[current]));
        return null;
      }
      if (segType == FileSystemEntityType.link) {
        final onDataPathChain =
            p.equals(current, d) || p.isWithin(current, d);
        if (defaultSourceAliasAllowed && onDataPathChain) {
          continue; // 仅允许 App.dataPath 的祖先系统别名段/D 本身。
        }
        out.add(_blocker(
            'pathAncestorIsLink', '$label 路径中存在链接/联接（不能通过别名绕过嵌套校验）：$current',
            paths: <String>[current, norm]));
        return null;
      }
    }
    final real = resolved;
    if (real == null) {
      out.add(_blocker('pathResolveFailed', '$label 无法解析真实路径：$norm',
          paths: <String>[norm]));
      return null;
    }
    if (!p.equals(real, norm)) {
      if (!defaultSourceAliasAllowed) {
        out.add(_blocker('pathAlias', '$label 规范路径与真实路径不一致（符号链接/联接别名）：$norm -> $real',
            paths: <String>[norm, real]));
        return null;
      }
    }
    if (p.equals(p.rootPrefix(real), real)) {
      out.add(_blocker('filesystemRoot', '$label 不能是文件系统根/盘符根：$norm',
          paths: <String>[norm]));
      return null;
    }
    return real;
  }

  final realFrom = validateOne('源根', from, isSource: true);
  final realTo = validateOne('目标根', to, isSource: false);

  // App.dataPath 规则：唯一允许在 D 内的是 <D>/download_pixiv。
  for (final entry in <(String, String?)>[('源根', realFrom), ('目标根', realTo)]) {
    final label = entry.$1;
    final real = entry.$2;
    if (real == null) continue;
    if (p.equals(real, d) || p.equals(real, dReal)) {
      out.add(_blocker('appDataPathItself', '$label 不能是 App.dataPath 自身：$real',
          paths: <String>[real]));
      continue;
    }
    if (p.isWithin(real, d) || p.isWithin(real, dReal)) {
      out.add(_blocker('appDataPathAncestor', '$label 是 App.dataPath 的祖先，可能覆盖应用数据：$real',
          paths: <String>[real, d]));
      continue;
    }
    final insideData = p.isWithin(d, real) ||
        p.isWithin(dReal, real) ||
        p.equals(real, d) ||
        p.equals(real, dReal);
    if (insideData) {
      // 统一用 canonical：允许默认根（canonical 或经系统别名到 canonical），
      // 不再同时要求 real==lexical（d≠dReal 时旧条件恒假，误拦 Android 默认源根）。
      final allowedDefault = defaultPixivCanonical != null &&
          p.equals(real, defaultPixivCanonical);
      if (!allowedDefault) {
        out.add(_blocker(
            'appDataPathDisallowed',
            '$label 位于 App.dataPath 内但只能是默认 Pixiv 根 <App.dataPath>/download_pixiv：$real；'
                '其它应用内部目录/普通下载根不得作为合并根',
            paths: <String>[real, defaultPixivLexical]));
      }
    }
  }

  if (realFrom != null && realTo != null) {
    if (p.equals(realFrom, realTo)) {
      out.add(_blocker('sameRoot', '源根与目标根不能是同一路径：$realFrom',
          paths: <String>[realFrom]));
    } else if (p.isWithin(realFrom, realTo)) {
      out.add(_blocker('nestedRoots', '目标根不能位于源根内：$realFrom ⊃ $realTo',
          paths: <String>[realFrom, realTo]));
    } else if (p.isWithin(realTo, realFrom)) {
      out.add(_blocker('nestedRoots', '源根不能位于目标根内：$realTo ⊃ $realFrom',
          paths: <String>[realTo, realFrom]));
    }
  }

  // 普通下载根 / 旧普通根：不能等于、包含或位于任一普通根内（双向）。
  final ordinary = <String>{
    _norm(p.join(d, 'download')),
    _norm(p.join(dReal, 'download')),
    if (ordinaryDownloadRoots != null)
      for (final r in ordinaryDownloadRoots)
        if (r.trim().isNotEmpty) _norm(r)
    else ...<String>{
      if (effectiveConfiguredDownloadRoot(
              appdata.settings[22].trim())
          .trim()
          .isNotEmpty)
        _norm(effectiveConfiguredDownloadRoot(appdata.settings[22].trim())),
    },
  };
  for (final label in <String, String?>{'源根': realFrom, '目标根': realTo}.keys) {
    final real = label == '源根' ? realFrom : realTo;
    if (real == null) continue;
    for (final root in ordinary) {
      if (root.trim().isEmpty) continue;
      final realRoot = _tryReal(root) ?? root;
      if (p.equals(real, root) ||
          p.equals(real, realRoot) ||
          p.isWithin(root, real) ||
          p.isWithin(real, root) ||
          p.isWithin(realRoot, real) ||
          p.isWithin(real, realRoot)) {
        out.add(_blocker(
            'ordinaryRootShared',
            '$label 与普通下载根共用/嵌套（不允许合并普通下载根或共享目录）：$real ↔ $root',
            paths: <String>[real, root]));
        break;
      }
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// 预检辅助：只读读取库身份/根级阻塞
// ---------------------------------------------------------------------------

String? _readOnlyLibraryId(String path) {
  try {
    final snapshot = inspectPixivLibraryReadOnly(_norm(path));
    final id = snapshot.libraryId?.trim() ?? '';
    return id.isEmpty ? null : id;
  } catch (_) {
    return null;
  }
}

String _describeDbIssues(List<PixivMergeDbIssue> issues) => issues
    .take(6)
    .map((issue) => '${issue.code}: ${issue.message}'
        '${issue.path == null ? '' : ' [${issue.path}]'}')
    .join('；');

bool _redirectEntryRelatedToSource(
  Map<String, String> redirects,
  String key,
  String value,
  String source,
) {
  bool related(String raw) {
    final norm = _norm(raw);
    return p.equals(norm, source) ||
        _sameLocation(norm, source) ||
        _sameLocation(_resolveWithRedirects(redirects, norm), source);
  }

  return related(key) || related(value);
}

/// 根级阻塞（§5.4）。只读；`ignoredOwnedPrefixes` 用于恢复时忽略 journal 已登记
/// 的自有 staging/probe/quarantine 路径。
Future<List<MergeBlocker>> _collectRootBlockers({
  required _MergeEnv env,
  required String sourceRoot,
  required String targetRoot,
  required PixivMergeReadOnlyLibrary source,
  required PixivMergeReadOnlyLibrary target,
  required _LocationsSnapshot locations,
  bool ignoreOwnJournal = false,
  List<String> ignoredOwnedPrefixes = const <String>[],
  bool checkCurrentRoot = true,
  bool checkRunningTask = true,
  bool requireSourcePixivRows = true,
}) async {
  final blockers = <MergeBlocker>[];
  final sourceLibId = source.libraryId ?? '';
  final targetLibId = target.libraryId ?? '';
  final redirects = locations.redirects;
  final guarded = <String>[sourceRoot, targetRoot];

  // 1) 源必须是当前生效根。
  if (checkCurrentRoot) {
    final configured = env.configuredPixivRoot;
    final raw = configured.isEmpty ? env.defaultPixivRoot : configured;
    final current = _resolveWithRedirects(redirects, raw);
    if (!p.equals(current, sourceRoot) &&
        !_sameLocation(current, sourceRoot)) {
      blockers.add(_blocker(
          'sourceNotCurrentRoot',
          '待合并的源根不是当前生效的 Pixiv 下载根；请从设置入口重新预检：当前 $current，传入 $sourceRoot',
          paths: <String>[current, sourceRoot]));
    }
  }

  // 2) 库结构与身份。
  if (!source.isValid) {
    blockers.add(_blocker('sourceLibraryInvalid',
        '源 Pixiv 库不合法/损坏：${_describeDbIssues(source.issues)}',
        paths: <String>[sourceRoot], detail: _describeDbIssues(source.issues)));
  }
  if (!target.isValid) {
    blockers.add(_blocker('targetLibraryInvalid', '目标 Pixiv 库不合法/损坏：${_describeDbIssues(target.issues)}',
        paths: <String>[targetRoot], detail: _describeDbIssues(target.issues)));
  }
  if (sourceLibId.isNotEmpty && targetLibId.isNotEmpty && sourceLibId == targetLibId) {
    blockers.add(_blocker(
        'sameLibraryId',
        '源根与目标是同一 Pixiv 库身份（不同目录副本），不能当作两个独立库合并；请先处理副本/迁移。',
        paths: <String>[sourceRoot, targetRoot]));
  }
  for (final side in <(String, PixivMergeReadOnlyLibrary, String)>[
    ('源', source, sourceRoot),
    ('目标', target, targetRoot),
  ]) {
    final label = side.$1;
    final snapshot = side.$2;
    final root = side.$3;
    if (snapshot.inactiveFolders.isNotEmpty) {
      blockers.add(_blocker(
          'inactiveFolders',
          '$label 库存在 inactive/回收站标记的文件夹，请先在应用内处理：'
              '${snapshot.inactiveFolders.map((r) => r['id']).join(', ')}',
          paths: <String>[root]));
    }
    if (snapshot.pendingOperations.isNotEmpty) {
      blockers.add(_blocker(
          'pendingPixivOperations',
          '$label 库存在未完成/回收站 Pixiv 文件夹操作（${snapshot.pendingOperations.length} 条），请先继续/完成后再合并',
          paths: <String>[root]));
    }
    final trashed = snapshot.operations
        .where((row) => row['stage']?.toString() == 'trashed')
        .toList();
    if (trashed.isNotEmpty) {
      blockers.add(_blocker('folderTrash',
          '$label 库存在回收站文件夹操作（${trashed.length} 条），请先在应用内恢复或清理',
          paths: <String>[root]));
    }
    if (Directory(p.join(root, '.pixiv_folder_trash')).existsSync()) {
      blockers.add(_blocker('folderTrashDirectory',
          '$label 库存在 .pixiv_folder_trash 回收站目录，请先在应用内处理',
          paths: <String>[p.join(root, '.pixiv_folder_trash')]));
    }
  }

  // 3) target redirect / T-M4 / 其它 roots、redirect 指向目标或同 libraryId。
  final targetIsRedirectKey = redirects.entries
      .any((entry) => p.equals(_norm(entry.key), targetRoot));
  if (targetIsRedirectKey) {
    blockers.add(_blocker(
        'targetIsRedirectKey',
        '目标根是 pixiv_library_locations.json 的 redirects key（无论值指向哪里），'
            '请先处理 redirect/位置别名后再合并：$targetRoot',
        paths: <String>[targetRoot]));
  }
  final targetResolved = _resolveWithRedirects(redirects, targetRoot);
  if (!p.equals(targetResolved, targetRoot)) {
    blockers.add(_blocker(
        'targetResolvesElsewhere',
        '目标根未解析到自身（被 redirect 指向 $targetResolved），拒绝切根候选：$targetRoot',
        paths: <String>[targetRoot, targetResolved]));
  }
  for (final rawRoot in locations.roots) {
    if (rawRoot.trim().isEmpty) continue;
    final candidate = _norm(rawRoot);
    final resolved = _resolveWithRedirects(redirects, candidate);
    final sourceRelated = p.equals(candidate, sourceRoot) ||
        _sameLocation(candidate, sourceRoot) ||
        _sameLocation(resolved, sourceRoot);
    if (sourceRelated) continue;
    if (p.equals(candidate, targetRoot)) continue; // canonicalTarget 自身允许。
    if (p.equals(resolved, targetRoot) ||
        _sameLocation(candidate, targetRoot) ||
        _sameLocation(resolved, targetRoot)) {
      blockers.add(_blocker(
          'otherRootPointsToTarget',
          'locations.roots 中存在除目标自身外仍指向目标根的条目，不能静默删除/忽略：$rawRoot → $resolved',
          paths: <String>[rawRoot, resolved, targetRoot]));
      continue;
    }
    final id = _readOnlyLibraryId(candidate);
    if (id != null && id == targetLibId) {
      blockers.add(_blocker(
          'otherRootHasTargetLibraryId',
          'locations.roots 中存在与目标同 libraryId 的其它目录副本，拒绝合并：$rawRoot',
          paths: <String>[rawRoot]));
    }
  }
  for (final entry in redirects.entries) {
    if (_redirectEntryRelatedToSource(
        redirects, entry.key, entry.value, sourceRoot)) {
      continue; // 切根时会移除的源相关项。
    }
    final key = _norm(entry.key);
    final value = _norm(entry.value);
    final keyResolved = _resolveWithRedirects(redirects, key);
    final valueResolved = _resolveWithRedirects(redirects, value);
    if (p.equals(key, targetRoot) ||
        _sameLocation(keyResolved, targetRoot) ||
        _sameLocation(valueResolved, targetRoot)) {
      blockers.add(_blocker(
          'otherRedirectPointsToTarget',
          'redirects 中存在指向目标根的其它条目，不能静默删除目标别名：${entry.key} → ${entry.value}',
          paths: <String>[entry.key, entry.value, targetRoot]));
      continue;
    }
    for (final endpoint in <String>[key, value]) {
      final id = _readOnlyLibraryId(endpoint);
      if (id != null && id == targetLibId) {
        blockers.add(_blocker(
            'redirectHasTargetLibraryId',
            'redirects 端点 $endpoint 带有目标库 libraryId（同身份副本），拒绝合并',
            paths: <String>[endpoint]));
        break;
      }
    }
  }

  // 4) M2 journal / 其它迁移任务 / M4 锁。
  if (File(p.join(env.dataPath, 'pixiv_root_move.json')).existsSync()) {
    blockers.add(_blocker(
        'pendingPixivRootMove', '存在未完成的 Pixiv 根搬迁（pixiv_root_move.json），请先完成后再合并',
        paths: <String>[p.join(env.dataPath, 'pixiv_root_move.json')]));
  }
  bool taskRunning;
  String? taskKind;
  if (env.options.migrationTaskRunning != null) {
    taskRunning = env.options.migrationTaskRunning!;
    taskKind = env.options.migrationTaskKind;
  } else {
    final controller = MigrationTaskController.instance;
    taskRunning = controller.isRunning;
    taskKind = controller.current?.kind;
  }
  if (checkRunningTask && taskRunning) {
    blockers.add(_blocker(
        'migrationTaskRunning',
        '有迁移任务正在运行（${taskKind ?? '未知'}）；请等待或显式停止后再合并',
        paths: const <String>[]));
  }
  bool m4Locked;
  if (env.options.downloadMigrationLocked != null) {
    m4Locked = env.options.downloadMigrationLocked!;
  } else {
    m4Locked = OnlineDownloadManager.instance.isDownloadMigrationLocked;
  }
  if (m4Locked) {
    blockers.add(_blocker('downloadMigrationLocked',
        '在线下载目录迁移正在持锁（M4），请等待完成后再合并'));
  }

  // 5) journal：新建合并必须没有 journal；恢复重检时忽略自己的 journal。
  if (!ignoreOwnJournal) {
    final status = env.store.readJournalStatusOnly();
    if (status.exists) {
      blockers.add(_blocker(
          status.isValid ? 'mergeJournalExists' : 'mergeJournalCorrupt',
          status.isValid
              ? '已有未完成的 Pixiv 库合并 journal（mergeId=${status.mergeId}）；只允许从恢复入口继续，不能新建第二条'
              : '已有损坏/不可读/不支持版本的合并 journal；保留 ${status.path} 等诊断，不要删除',
          paths: <String>[status.path],
          detail: status.error));
    }
  }

  // 6) 相关未完成任务 / 队列残留。无关普通任务不阻塞。
  final libIds = <String>{sourceLibId, targetLibId}..remove('');
  final related = <String>{};
  List<PixivLibraryMergeTaskSnapshot> taskSnapshots;
  if (env.options.downloadTasks != null) {
    taskSnapshots = env.options.downloadTasks!;
  } else {
    taskSnapshots = <PixivLibraryMergeTaskSnapshot>[
      for (final task in OnlineDownloadManager.instance.tasks)
        PixivLibraryMergeTaskSnapshot(
          title: task.taskTitle,
          sourceKey: task.sourceKey,
          completed: task.completed,
          state: task.completed
              ? 'completed'
              : task.cancelled
                  ? 'cancelled'
                  : task.error != null
                      ? 'error'
                      : task.paused
                          ? 'paused'
                          : 'active',
          chapterRoot: task.chapterRoot,
          pixivTarget: task.pixivTarget,
        ),
    ];
  }
  for (final task in taskSnapshots) {
    if (task.completed) continue;
    if (_taskSnapshotRelated(task, guarded, libIds, env, redirects, source, target)) {
      related.add('${task.title.isEmpty ? '(未命名任务)' : task.title}（${task.state}）');
    }
  }
  for (final root in env.ordinaryDownloadRoots()) {
    final queueFile = File(p.join(root, 'download_queue.json'));
    if (!queueFile.existsSync()) continue;
    try {
      final decoded = jsonDecode(queueFile.readAsStringSync());
      if (decoded is! List) {
        blockers.add(_blocker('downloadQueueUnreadable',
            'download_queue.json 不是数组，无法只读判定相关任务；拒绝合并直到用户处理：${queueFile.path}',
            paths: <String>[queueFile.path]));
        continue;
      }
      for (final raw in decoded) {
        if (raw is! Map) continue;
        final map = <String, Object?>{
          for (final entry in raw.entries) entry.key.toString(): entry.value,
        };
        final targetRaw = map['target'];
        Map<String, String>? targetMap;
        if (targetRaw is Map) {
          targetMap = <String, String>{
            for (final e in targetRaw.entries)
              if (e.value != null) e.key.toString(): e.value.toString(),
          };
        }
        final error = map['error']?.toString() ?? '';
        final cancelled = map['cancelled'] == true;
        final paused = map['paused'] == true;
        final state = cancelled
            ? 'cancelled'
            : error.isNotEmpty
                ? 'error'
                : paused
                    ? 'paused'
                    : 'active';
        final title = map['baseName']?.toString() ??
            map['title']?.toString() ??
            map['id']?.toString() ??
            '(队列任务)';
        final snapshot = PixivLibraryMergeTaskSnapshot(
          title: title,
          sourceKey: map['sourceKey']?.toString() ?? '',
          state: state,
          completed: false,
          chapterRoot: map['chapterRoot']?.toString(),
          pixivTarget: targetMap,
        );
        if (_taskSnapshotRelated(snapshot, guarded, libIds, env, redirects, source, target)) {
          related.add('${snapshot.title}（$state，队列文件）');
        }
      }
    } catch (error) {
      blockers.add(_blocker('downloadQueueUnreadable',
          '读取 download_queue.json 失败（不能把未知当无关）；请用户检查后重试：${queueFile.path}（$error）',
          paths: <String>[queueFile.path]));
    }
  }
  if (related.isNotEmpty) {
    blockers.add(_blocker(
        'relatedDownloadTasks',
        '存在与本次合并相关的未完成下载任务（${related.length} 个）：${related.take(8).join('、')}'
            '${related.length > 8 ? ' 等' : ''}。请先在下载列表等待完成/取消并清理后重新预检；'
            '本流程不会自动暂停、取消或改写任务或队列。',
        detail: related.join('\n')));
  }

  // 7) 活跃 lease/写入、pending 下载。
  if (PixivLibrary(sourceRoot).hasActiveWrites) {
    blockers.add(_blocker('sourceHasActiveWrites', '源根存在活跃写入 lease，请等待写入完成后再合并',
        paths: <String>[sourceRoot]));
  }
  if (PixivLibrary(targetRoot).hasActiveWrites) {
    blockers.add(_blocker('targetHasActiveWrites', '目标根存在活跃写入 lease，请等待写入完成后再合并',
        paths: <String>[targetRoot]));
  }
  for (final side in <(String, PixivMergeReadOnlyLibrary)>[('源', source), ('目标', target)]) {
    final label = side.$1;
    PixivLibrary? library;
    try {
      library = PixivLibrary(side.$2.root);
      for (final folder in library.folders()) {
        if (PixivLibrary.hasPendingDownloads?.call(folder) == true) {
          blockers.add(_blocker('folderHasPendingDownloads',
              '$label 文件夹存在未完成下载，请先处理：${folder.path}',
              paths: <String>[folder.path]));
        }
      }
    } catch (error) {
      blockers.add(_blocker('libraryActiveCheckFailed',
          '$label 库活跃写入/待下载检查失败（保守阻塞）：$error',
          paths: <String>[side.$2.root]));
    }
    library = null;
  }

  // 8) 暂存/部分产物、回收站残留、自有残留。
  void scanTree(String root, String label) {
    final visited = <String>{};
    final stack = <Directory>[Directory(root)];
    while (stack.isNotEmpty) {
      final directory = stack.removeLast();
      if (!visited.add(_norm(directory.path))) continue;
      List<FileSystemEntity> entries;
      try {
        entries = directory.listSync(followLinks: false);
      } catch (error) {
        blockers.add(_blocker('pathUnreadable', '$label 目录不可读（拒绝合并）：${directory.path}（$error）',
            paths: <String>[directory.path]));
        continue;
      }
      for (final entity in entries) {
        final name = p.basename(entity.path);
        final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
        if (type == FileSystemEntityType.link) continue; // 不跟随；行/内容扫描另行判定。
        if (name.startsWith('.pixiv_download_') || name.startsWith('.pixiv_pending_')) {
          blockers.add(_blocker('pendingArtifact', '$label 存在未完成的下载/暂存产物，请先处理：${entity.path}',
              paths: <String>[entity.path]));
          continue;
        }
        if (name.startsWith('.pixiv_merge_')) {
          final normalized = _norm(entity.path);
          final owned = ignoredOwnedPrefixes.any((prefix) =>
              p.equals(_norm(prefix), normalized) || p.isWithin(_norm(prefix), normalized));
          if (!owned) {
            blockers.add(_blocker('mergeArtifactResidual',
                '$label 存在无本次 journal 归属的 .pixiv_merge_* 残留；不自动删除，请人工确认后处理：${entity.path}',
                paths: <String>[entity.path]));
          }
          continue;
        }
        if (name == '.pixiv_folder_trash') {
          blockers.add(_blocker('folderTrashDirectory',
              '$label 存在 .pixiv_folder_trash 回收站目录，请先在应用内处理：${entity.path}',
              paths: <String>[entity.path]));
          continue;
        }
        if (type == FileSystemEntityType.directory) stack.add(Directory(entity.path));
      }
    }
  }

  scanTree(sourceRoot, '源根');
  scanTree(targetRoot, '目标根');

  // 9) local_trash.db 引用源/目标根（只读，不调用 relocate）。
  blockers.addAll(_trashBlockers(env, guarded));

  // 10) 源没有 Pixiv 行：拒绝（必须至少一条）。
  if (requireSourcePixivRows && source.isValid) {
    var pixivRows = 0;
    for (final folder in source.folders) {
      for (final row in folder.rows) {
        if (isPixivMergeDownloadRow(
            id: row['id']?.toString() ?? '', rawJson: row['json']?.toString() ?? '')) {
          pixivRows++;
        }
      }
    }
    if (pixivRows == 0) {
      blockers.add(_blocker('noPixivWorks', '源库没有 Pixiv 作品可合并；没有可归入成功/重复/冲突的源行，拒绝切根与写盘',
          paths: <String>[sourceRoot]));
    }
  }

  return blockers;
}

bool _taskSnapshotRelated(
  PixivLibraryMergeTaskSnapshot task,
  List<String> guardedRoots,
  Set<String> libraryIds,
  _MergeEnv env,
  Map<String, String> redirects,
  PixivMergeReadOnlyLibrary source,
  PixivMergeReadOnlyLibrary target,
) {
  final chapterRoot = task.chapterRoot?.trim() ?? '';
  if (chapterRoot.isNotEmpty && _isWithinAnyRoot(chapterRoot, guardedRoots)) {
    return true;
  }
  if (task.sourceKey == 'pixiv') {
    final targetMap = task.pixivTarget;
    if (targetMap == null) return true; // 无法解析目标 → 保守按相关。
    final root = targetMap['root']?.trim() ?? '';
    if (root.isEmpty) return true;
    final resolved = _resolveWithRedirects(redirects, root);
    if (_isWithinAnyRoot(resolved, guardedRoots)) return true;
    final libraryId = targetMap['libraryId']?.trim() ?? '';
    if (libraryId.isEmpty) return true; // 无法证明无关。
    if (libraryIds.contains(libraryId)) return true;
    final folderId = targetMap['folderId']?.trim() ?? '';
    if (folderId.isNotEmpty) {
      // 同 folder id 命中源/目标库的 folder → 相关（防旧任务缺 root 时漏判）。
      for (final folder in <PixivMergeReadOnlyFolder>[
        ...source.folders,
        ...target.folders,
      ]) {
        if (folder.id == folderId) return true;
      }
    }
    return false;
  }
  if (chapterRoot.isNotEmpty) return false;
  // 未解析章目录的普通任务：按它实际会用的下载根候选判定。
  for (final root in env.ordinaryDownloadRoots()) {
    if (_isWithinAnyRoot(root, guardedRoots)) return true;
  }
  return false;
}

List<MergeBlocker> _trashBlockers(_MergeEnv env, List<String> guardedRoots) {
  final trashPath = p.join(env.dataPath, 'local_trash.db');
  final file = File(trashPath);
  if (!file.existsSync()) return const <MergeBlocker>[];
  Database? db;
  try {
    db = sqlite3.open(trashPath, mode: OpenMode.readOnly);
    final tableRows = db.select(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='local_trash'",
    );
    if (tableRows.isEmpty) return const <MergeBlocker>[];
    final columns = db
        .select('PRAGMA table_info(local_trash)')
        .map((row) => row['name']?.toString() ?? '')
        .toSet();
    final rows = db.select('SELECT * FROM local_trash');
    final hits = <String, String>{};
    for (final row in rows) {
      final id = row['id']?.toString() ?? '';
      for (final column in const <String>[
        'original_path',
        'trashed_path',
        'source_db_path',
      ]) {
        if (!columns.contains(column)) continue;
        final value = row[column]?.toString() ?? '';
        if (value.trim().isEmpty) continue;
        _addTrashHit(hits, id, column, value, guardedRoots);
      }
      if (columns.contains('snapshot_json')) {
        final snapshot = row['snapshot_json']?.toString() ?? '';
        if (snapshot.trim().isNotEmpty) {
          try {
            final decoded = jsonDecode(snapshot);
            _collectTrashJsonStrings(decoded, (value) {
              _addTrashHit(hits, id, 'snapshot_json', value, guardedRoots);
            });
          } catch (_) {
            // 旧记录快照不一定是 JSON；不因不可解析而阻塞（路径列仍检查）。
          }
        }
      }
    }
    if (hits.isEmpty) return const <MergeBlocker>[];
    return <MergeBlocker>[
      _blocker(
          'trashReferencesRoots',
          '回收站有 ${hits.length} 条记录引用源/目标根或其内部路径；请先在应用内恢复或清理回收站后再合并（本流程不会调用回收站重定位）：'
              '${hits.values.take(5).join('；')}',
          paths: hits.keys.toList(),
          detail: hits.values.join('\n')),
    ];
  } catch (error) {
    return <MergeBlocker>[
      _blocker('trashInspectFailed',
          '无法只读检查 local_trash.db（不能把未知当无关）：$trashPath（$error）',
          paths: <String>[trashPath]),
    ];
  } finally {
    db?.dispose();
  }
}

void _addTrashHit(Map<String, String> hits, String id, String column, String value,
    List<String> guardedRoots) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return;
  if (!p.isAbsolute(trimmed)) return;
  if (!_isWithinAnyRoot(trimmed, guardedRoots)) return;
  hits[_norm(trimmed)] = '回收站记录 $id/$column：$trimmed';
}

void _collectTrashJsonStrings(Object? value, void Function(String) visit) {
  if (value is String) {
    visit(value);
  } else if (value is Map) {
    for (final entry in value.values) {
      _collectTrashJsonStrings(entry, visit);
    }
  } else if (value is List) {
    for (final item in value) {
      _collectTrashJsonStrings(item, visit);
    }
  }
}

// ---------------------------------------------------------------------------
// 预检主体：分类、文件夹映射、保留项、指纹、空间
// ---------------------------------------------------------------------------

class _SourceRow {
  _SourceRow({
    required this.folderIndex,
    required this.folder,
    required this.row,
  });

  final int folderIndex;
  final PixivMergeReadOnlyFolder folder;
  final Map<String, Object?> row;

  String get id => row['id']?.toString() ?? '';
  String get jsonText => row['json']?.toString() ?? '';
  String get directory => row['directory']?.toString() ?? '';
  bool get isPixiv => isPixivMergeDownloadRow(id: id, rawJson: jsonText);

  String get itemKey => '${folder.id}|$id';

  String? entityPath;
  String sourceName = '';
  MergeSourceRowSnapshot? snapshot;
  PixivEntityManifest? manifest;
  String? conflictReason;
  String? conflictMessage;
  int bytes = 0;

  bool get valid => manifest != null && conflictReason == null;
  PixivManifestSummary? get summary =>
      manifest == null ? null : PixivManifestSummary.fromManifest(manifest!);
}

class _TargetRow {
  _TargetRow({required this.folderIndex, required this.folder, required this.row});

  final int folderIndex;
  final PixivMergeReadOnlyFolder folder;
  final Map<String, Object?> row;

  String get id => row['id']?.toString() ?? '';
  String get jsonText => row['json']?.toString() ?? '';
  String get directory => row['directory']?.toString() ?? '';
  bool get isPixiv => isPixivMergeDownloadRow(id: id, rawJson: jsonText);
  String? entityPath;
  PixivEntityManifest? manifest;
  String? brokenReason;
}

String? _safeRowEntityPath(String folderPath, String directory) {
  if (directory.trim().isEmpty) return null;
  if (directory.contains('\x00')) return null;
  if (p.isAbsolute(directory)) {
    final norm = _norm(directory);
    if (p.equals(norm, _norm(folderPath))) return null;
    if (!p.equals(_norm(p.dirname(norm)), _norm(folderPath))) return null;
    if (p.basename(norm).isEmpty) return null;
    return norm;
  }
  if (directory == '.' || directory == '..') return null;
  if (p.basename(directory) != directory) return null;
  if (directory.contains('/') || directory.contains('\\')) return null;
  return p.join(_norm(folderPath), directory);
}

bool _jsonStringsReferenceRoot(String rawJson, String sourceRoot) {
  if (rawJson.trim().isEmpty) return false;
  Object? decoded;
  try {
    decoded = jsonDecode(rawJson);
  } catch (_) {
    return false;
  }
  var hit = false;
  void visit(Object? value) {
    if (hit) return;
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) return;
      if (!p.isAbsolute(trimmed)) return;
      try {
        if (_isWithinAnyRoot(trimmed, <String>[sourceRoot])) hit = true;
      } catch (_) {
        // 值不是合法路径字符串。
      }
    } else if (value is Map) {
      for (final v in value.values) {
        visit(v);
      }
    } else if (value is List) {
      for (final v in value) {
        visit(v);
      }
    }
  }

  visit(decoded);
  return hit;
}

String _sourceConflictReason(Object error) {
  if (error is PixivMergeContentException) return error.reason;
  if (error is PixivMergeWorkerException) return error.reason;
  return MergeReasonCode.entityUnreadable.wire;
}

/// 把失败原因规范到已知的代码空间（未知文本不作为稳定代码）。
String _knownReason(String? raw, {String fallback = 'entityUnreadable'}) {
  if (raw == null || raw.isEmpty) return fallback;
  for (final reason in MergeReasonCode.values) {
    if (reason.wire == raw) return raw;
  }
  for (final form in PixivForm.values) {
    if (form.wire == raw) return raw;
  }
  return fallback;
}

class _PreflightDraft {
  _PreflightDraft({
    required this.plan,
    this.space,
    this.warnings = const <String>[],
    this.manifests = const <String, PixivEntityManifest>{},
  });
  final MergePlan plan;
  final MergeSpaceEstimate? space;
  final List<String> warnings;
  final Map<String, PixivEntityManifest> manifests;
}

Future<_PreflightDraft> _buildPreflight({
  required _MergeEnv env,
  required String from,
  required String to,
  bool ignoreOwnJournal = false,
  List<String> ignoredOwnedPrefixes = const <String>[],
  bool checkCurrentRoot = true,
  bool checkRunningTask = true,
}) async {
  final normFrom = _norm(from);
  final normTo = _norm(to);
  MergePlan emptyPlan(List<MergeBlocker> blockers,
          {String sourceLibraryId = '', String targetLibraryId = ''}) =>
      MergePlan(
        sourceRoot: normFrom,
        targetRoot: normTo,
        sourceLibraryId: sourceLibraryId,
        targetLibraryId: targetLibraryId,
        blockers: blockers,
        summary: const MergeSummary(),
      );

  final pathBlockers = validatePixivMergeRoots(
    from: from,
    to: to,
    dataPath: env.dataPath,
    ordinaryDownloadRoots: env.ordinaryDownloadRoots(),
  );
  if (pathBlockers.isNotEmpty) {
    return _PreflightDraft(plan: emptyPlan(pathBlockers));
  }

  _LocationsSnapshot locations;
  try {
    locations = _readLocationsSnapshot(env.dataPath);
  } on _LocationsCorrupt catch (error) {
    return _PreflightDraft(
      plan: emptyPlan(<MergeBlocker>[
        _blocker('locationsCorrupt',
            'pixiv_library_locations.json 损坏/结构不合法；保留现场，不写入、不切根：${error.message}',
            paths: <String>[p.join(env.dataPath, 'pixiv_library_locations.json')]),
      ]),
    );
  }

  final source = inspectPixivLibraryReadOnly(normFrom);
  final target = inspectPixivLibraryReadOnly(normTo);
  final rootBlockers = await _collectRootBlockers(
    env: env,
    sourceRoot: normFrom,
    targetRoot: normTo,
    source: source,
    target: target,
    locations: locations,
    ignoreOwnJournal: ignoreOwnJournal,
    ignoredOwnedPrefixes: ignoredOwnedPrefixes,
    checkCurrentRoot: checkCurrentRoot,
    checkRunningTask: checkRunningTask,
  );

  final sourceValid = source.isValid;
  final targetValid = target.isValid;
  final sourceLibraryId = source.libraryId ?? '';
  final targetLibraryId = target.libraryId ?? '';
  if (!sourceValid || !targetValid) {
    return _PreflightDraft(
      plan: emptyPlan(rootBlockers,
          sourceLibraryId: sourceLibraryId, targetLibraryId: targetLibraryId),
    );
  }
  if (sourceLibraryId == targetLibraryId) {
    return _PreflightDraft(
      plan: emptyPlan(rootBlockers,
          sourceLibraryId: sourceLibraryId, targetLibraryId: targetLibraryId),
    );
  }

  // ---- 1. 源行与 manifest（只读、只算候选） ----
  final sourceFolders = <PixivMergeReadOnlyFolder>[
    ...source.folders.where((f) => f.id == 'root'),
    ...source.folders.where((f) => f.id != 'root'),
  ];
  final targetFolders = <PixivMergeReadOnlyFolder>[
    ...target.folders.where((f) => f.id == 'root'),
    ...target.folders.where((f) => f.id != 'root'),
  ];

  final sourcePixiv = <_SourceRow>[];
  final sourceNonPixiv = <_SourceRow>[];
  final sourceNameRefs = <String, Set<String>>{}; // folderId → referenced abs paths
  final targetNameRefs = <String, Set<String>>{};

  for (var fi = 0; fi < sourceFolders.length; fi++) {
    final folder = sourceFolders[fi];
    final refs = sourceNameRefs.putIfAbsent(folder.id, () => <String>{});
    for (final row in folder.rows) {
      final info = _SourceRow(folderIndex: fi, folder: folder, row: row);
      final path = _safeRowEntityPath(folder.absolutePath, info.directory);
      if (path != null) refs.add(_norm(path));
      if (info.isPixiv) {
        sourcePixiv.add(info);
      } else {
        sourceNonPixiv.add(info);
      }
    }
  }
  for (var fi = 0; fi < targetFolders.length; fi++) {
    final folder = targetFolders[fi];
    final refs = targetNameRefs.putIfAbsent(folder.id, () => <String>{});
    for (final row in folder.rows) {
      final path = _safeRowEntityPath(folder.absolutePath, row['directory']?.toString() ?? '');
      if (path != null) refs.add(_norm(path));
    }
  }
  // 活动子 folder 自身的目录不是未知项（root 直属子目录），加入 root 引用集。
  for (final folder in sourceFolders) {
    if (folder.id != 'root') {
      sourceNameRefs['root']?.add(_norm(folder.absolutePath));
    }
  }
  for (final folder in targetFolders) {
    if (folder.id != 'root') {
      targetNameRefs['root']?.add(_norm(folder.absolutePath));
    }
  }

  // 源 manifest（只对 Pixiv 行；与目标比较需要的都算）。
  for (final info in sourcePixiv) {
    info.snapshot = MergeSourceRowSnapshot.fromRow(info.row);
    final path = _safeRowEntityPath(info.folder.absolutePath, info.directory);
    info.entityPath = path;
    if (path == null) {
      info.conflictReason = MergeReasonCode.pathInvalid.wire;
      info.conflictMessage = '源行 directory 不是所在 folder 的直属安全子项：${info.directory}';
      continue;
    }
    info.sourceName = p.basename(path);
    if (!isPixivMergeWorkId(info.id)) {
      info.conflictReason = MergeReasonCode.idInvalid.wire;
      info.conflictMessage = '源行 ID 不是 pixiv<illustId> 形式：${info.id}';
      continue;
    }
    if (_jsonStringsReferenceRoot(info.jsonText, normFrom)) {
      info.conflictReason = MergeReasonCode.pathInvalid.wire;
      info.conflictMessage = '源行 json 含指向源根的绝对路径字段；不能擅自重写未知 JSON 语义，判冲突留源';
      continue;
    }
    try {
      final manifest = await buildEntityManifest(path);
      info.manifest = manifest;
      info.bytes = manifest.copyBytes;
    } catch (error) {
      info.conflictReason = _knownReason(_sourceConflictReason(error),
          fallback: MergeReasonCode.entityUnreadable.wire);
      info.conflictMessage = error.toString();
    }
  }

  // ---- 2. 源内按 workId 归组 ----
  final sourceGroups = <String, List<_SourceRow>>{};
  for (final info in sourcePixiv) {
    sourceGroups.putIfAbsent(info.id, () => <_SourceRow>[]).add(info);
  }

  // 目标全部同 ID 行（只为候选 ID 读 manifest，不读无关未知文件内容）。
  final targetPixivById = <String, List<_TargetRow>>{};
  for (var fi = 0; fi < targetFolders.length; fi++) {
    final folder = targetFolders[fi];
    for (final row in folder.rows) {
      final tr = _TargetRow(folderIndex: fi, folder: folder, row: row);
      if (!tr.isPixiv) continue;
      targetPixivById.putIfAbsent(tr.id, () => <_TargetRow>[]).add(tr);
    }
  }

  // 草稿项：以源行 itemKey 为键。
  final plans = <String, MergeItemPlan>{};
  final groupRep = <String, _SourceRow>{};
  final groupSourceDuplicates = <String, List<_SourceRow>>{};
  final groupFinalState = <String, MergeItemState>{};
  final groupReason = <String, String>{};
  String oldTargetFor(_SourceRow row) =>
      'local_download::pixiv_folder::$sourceLibraryId::${row.folder.id}::${row.id}';
  String newTargetFor(String targetFolderId, String workId) =>
      'local_download::pixiv_folder::$targetLibraryId::$targetFolderId::$workId';

  MergeItemPlan baseItem(_SourceRow row) => MergeItemPlan(
        itemKey: row.itemKey,
        workId: row.id,
        rowId: row.id,
        title: row.row['title']?.toString() ?? '',
        subtitle: row.row['subtitle']?.toString() ?? '',
        sourceFolderId: row.folder.id,
        sourceFolderName: row.folder.name,
        sourceName: row.sourceName.isEmpty ? p.basename(row.directory) : row.sourceName,
        sourcePath: row.entityPath ?? p.join(row.folder.absolutePath, row.directory),
        sourceRow: row.snapshot,
        manifest: row.summary,
        state: MergeItemState.conflict,
        reason: row.conflictReason ?? MergeReasonCode.unknown.wire,
        reasonMessage: row.conflictMessage,
        oldTarget: oldTargetFor(row),
        historyStatus: MergeHistoryMapStatus.skipped,
      );

  void addConflict(_SourceRow row, String reason, String? message,
      {String? targetFolderId, String? targetFolderName, String? targetPath}) {
    plans[row.itemKey] = baseItem(row).copyWith(
      state: MergeItemState.conflict,
      reason: reason,
      reasonMessage: message,
      targetFolderId: targetFolderId,
      targetFolderName: targetFolderName,
      targetPath: targetPath,
      historyStatus: MergeHistoryMapStatus.skipped,
    );
  }

  for (final entry in sourceGroups.entries) {
    final workId = entry.key;
    final rows = entry.value;
    final first = rows.first;
    groupRep[workId] = first;
    if (rows.length > 1) groupSourceDuplicates[workId] = rows.sublist(1);

    if (rows.length == 1) {
      final row = first;
      if (!row.valid) {
        addConflict(row, row.conflictReason!, row.conflictMessage);
        groupFinalState[workId] = MergeItemState.conflict;
        groupReason[workId] = row.conflictReason!;
        continue;
      }
    } else {
      final allValid = rows.every((r) => r.valid);
      if (!allValid) {
        final reasons = rows
            .map((r) => r.conflictReason)
            .whereType<String>()
            .toSet();
        final reason = MergeReasonCode.sourceIdVarianceConflict.wire;
        for (final row in rows) {
          addConflict(row, reason,
              '源内同 ID 多份中有无法解析/损坏的行（${reasons.join(', ')}）；全部源行判冲突、全部留源、不映射');
        }
        groupFinalState[workId] = MergeItemState.conflict;
        groupReason[workId] = reason;
        continue;
      }
      final variants = <String>{
        for (final r in rows)
          '${r.manifest!.form.wire}|${r.manifest!.canonicalDigest}',
      };
      if (variants.length != 1) {
        for (final row in rows) {
          addConflict(row, MergeReasonCode.sourceIdVarianceConflict.wire,
              '源内同 ID 多份的形态或内容不同；不任选版本，全部留源');
        }
        groupFinalState[workId] = MergeItemState.conflict;
        groupReason[workId] = MergeReasonCode.sourceIdVarianceConflict.wire;
        continue;
      }
    }

    // 源代表行有效：与目标同 ID 比较。
    final rep = first;
    final repManifest = rep.manifest!;
    final targetRows = targetPixivById[workId] ?? const <_TargetRow>[];
    if (targetRows.isNotEmpty) {
      String? brokenMessage;
      for (final tr in targetRows) {
        final path = _safeRowEntityPath(tr.folder.absolutePath, tr.directory);
        tr.entityPath = path;
        if (path == null) {
          tr.brokenReason = MergeReasonCode.pathInvalid.wire;
          brokenMessage = '目标同 ID 行路径非法：${tr.directory}';
          continue;
        }
        try {
          tr.manifest = await buildEntityManifest(path);
        } catch (error) {
          tr.brokenReason = _sourceConflictReason(error);
          brokenMessage = '目标同 ID 行实体无法解析：$error';
        }
      }
      String? targetHintPath;
      String? targetHintFolderId;
      String? targetHintFolderName;
      for (final tr in targetRows) {
        if (tr.entityPath == null) continue;
        targetHintPath = tr.entityPath;
        targetHintFolderId = tr.folder.id;
        targetHintFolderName = tr.folder.name;
        break;
      }
      if (brokenMessage != null) {
        targetHintFolderId ??= targetRows.first.folder.id;
        targetHintFolderName ??= targetRows.first.folder.name;
        for (final row in rows) {
          addConflict(row, MergeReasonCode.targetRowBroken.wire, brokenMessage,
              targetFolderId: targetHintFolderId,
              targetFolderName: targetHintFolderName,
              targetPath: targetHintPath);
        }
        groupFinalState[workId] = MergeItemState.conflict;
        groupReason[workId] = MergeReasonCode.targetRowBroken.wire;
        continue;
      }
      final targetVariants = <String>{
        for (final tr in targetRows)
          '${tr.manifest!.form.wire}|${tr.manifest!.canonicalDigest}',
      };
      if (targetVariants.length > 1) {
        for (final row in rows) {
          addConflict(row, MergeReasonCode.targetSameIdMultipleVersions.wire,
              '目标库同 ID 存在多个不同形态/内容的版本；不自动选版本、不覆盖，全部留源',
              targetFolderId: targetHintFolderId,
              targetFolderName: targetHintFolderName,
              targetPath: targetHintPath);
        }
        groupFinalState[workId] = MergeItemState.conflict;
        groupReason[workId] = MergeReasonCode.targetSameIdMultipleVersions.wire;
        continue;
      }
      final targetOne = targetRows.first.manifest!;
      if (targetOne.form != repManifest.form) {
        for (final row in rows) {
          addConflict(row, MergeReasonCode.formMismatch.wire,
              '源形态 ${repManifest.form.wire} 与目标同 ID 形态 ${targetOne.form.wire} 不同；不互认、留源',
              targetFolderId: targetHintFolderId,
              targetFolderName: targetHintFolderName,
              targetPath: targetHintPath);
        }
        groupFinalState[workId] = MergeItemState.conflict;
        groupReason[workId] = MergeReasonCode.formMismatch.wire;
        continue;
      }
      if (targetOne.canonicalDigest != repManifest.canonicalDigest) {
        for (final row in rows) {
          addConflict(row, MergeReasonCode.targetSameIdDifferentContent.wire,
              '目标库同 ID 内容不同（同形态但 manifest 不一致）；不覆盖、留源',
              targetFolderId: targetHintFolderId,
              targetFolderName: targetHintFolderName,
              targetPath: targetHintPath);
        }
        groupFinalState[workId] = MergeItemState.conflict;
        groupReason[workId] = MergeReasonCode.targetSameIdDifferentContent.wire;
        continue;
      }
      // duplicate：目标规范条目 root 优先，否则 (position,id) 最小的 folder。
      _TargetRow canonical = targetRows.first;
      for (final tr in targetRows) {
        if (tr.folder.id == 'root') {
          canonical = tr;
          break;
        }
        if (canonical.folder.id != 'root' &&
            (tr.folder.position < canonical.folder.position ||
                (tr.folder.position == canonical.folder.position &&
                    tr.folder.id.compareTo(canonical.folder.id) < 0))) {
          canonical = tr;
        }
      }
      final newTarget = newTargetFor(canonical.folder.id, workId);
      for (final row in rows) {
        final it = baseItem(row).copyWith(
          state: MergeItemState.duplicate,
          reason: MergeReasonCode.duplicateInTarget.wire,
          reasonMessage: '目标库已有同 ID 同内容作品，源项保留原路径，不移动/不删除/不写目标',
          targetFolderId: canonical.folder.id,
          targetFolderName: canonical.folder.name,
          targetName: p.basename(canonical.entityPath!),
          targetPath: canonical.entityPath,
          targetRowId: workId,
          newTarget: newTarget,
          historyStatus: MergeHistoryMapStatus.mapped,
        );
        plans[row.itemKey] = it;
      }
      groupFinalState[workId] = MergeItemState.duplicate;
      groupReason[workId] = MergeReasonCode.duplicateInTarget.wire;
      continue;
    }

    // 目标无同 ID：候选 move（名字占位后续检查）。先记录 move 草稿。
    final move = baseItem(rep).copyWith(
      state: MergeItemState.move,
      reason: MergeReasonCode.moved.wire,
      reasonMessage: MergeReasonCode.moved.message,
      targetName: rep.sourceName,
      newTarget: null, // folder mapping 之后填。
      historyStatus: MergeHistoryMapStatus.mapped,
    );
    plans[rep.itemKey] = move;
    groupFinalState[workId] = MergeItemState.move;
    groupReason[workId] = MergeReasonCode.moved.wire;
  }

  // ---- 3. move 候选的同名占位/同批同名检查 ----
  // 源 folder → 目标 folder（root 固定 root；非 root 暂以 '@new:<源folderId>' 占位）。
  String targetFolderKeyOf(String sourceFolderId) =>
      sourceFolderId == 'root' ? 'root' : '@new:$sourceFolderId';
  final targetRootFolder = targetFolders.firstWhere((f) => f.id == 'root');
  final targetRootRowsById = <String, List<_TargetRow>>{};
  for (final folder in targetFolders) {
    if (folder.id != 'root') continue;
    for (final row in folder.rows) {
      final tr = _TargetRow(folderIndex: 0, folder: folder, row: row);
      targetRootRowsById.putIfAbsent(tr.id, () => <_TargetRow>[]).add(tr);
    }
  }

  // 统计同批同名（不同 ID）——需在写入 conflict 前以全部 move 候选为集合。
  final nameGroups = <String, List<_SourceRow>>{};
  for (final entry in plans.entries) {
    final item = entry.value;
    if (item.state != MergeItemState.move) continue;
    final rep = groupRep[item.workId]!;
    final key = '${targetFolderKeyOf(rep.folder.id)}|${rep.sourceName.toLowerCase()}';
    nameGroups.putIfAbsent(key, () => <_SourceRow>[]).add(rep);
  }
  final sameBatchConflicts = <String>{};
  for (final group in nameGroups.values) {
    if (group.map((r) => r.id).toSet().length > 1) {
      for (final r in group) {
        sameBatchConflicts.add(r.itemKey);
      }
    }
  }

  for (final key in sameBatchConflicts) {
    final item = plans[key]!;
    final rep = groupRep[item.workId]!;
    if (rep.folder.id == 'root') {
      addConflict(rep, MergeReasonCode.sameNameDifferentIdInPlan.wire,
          '同一目标文件夹（目标 root）下多个不同 ID 的候选拟用同名直属路径；不按先到先得，全部留源',
          targetFolderId: 'root',
          targetFolderName: targetRootFolder.name,
          targetPath: p.join(normTo, rep.sourceName));
    } else {
      addConflict(rep, MergeReasonCode.sameNameDifferentIdInPlan.wire,
          '同一源文件夹内多个不同 ID 的候选拟用同名直属路径；不按先到先得，全部留源');
    }
    groupFinalState[rep.id] = MergeItemState.conflict;
    groupReason[rep.id] = MergeReasonCode.sameNameDifferentIdInPlan.wire;
  }

  // 目标 root 既有占位检查（非 root 源夹将来新建空目标夹，不预读未知内容）。
  for (final entry in plans.entries.toList()) {
    final item = entry.value;
    if (item.state != MergeItemState.move) continue;
    final rep = groupRep[item.workId]!;
    if (rep.folder.id != 'root') continue; // 新目标夹无既有内容。
    final finalPath = p.join(normTo, rep.sourceName);
    final String? reason;
    String? message;
    String? hitRowId;
    for (final tr in targetRootRowsById[rep.id] ?? const <_TargetRow>[]) {
      final trPath = _safeRowEntityPath(targetRootFolder.absolutePath, tr.directory);
      if (trPath != null && p.equals(trPath, finalPath)) {
        hitRowId = tr.id;
        break;
      }
    }
    if (hitRowId == null) {
      for (final row in targetRootFolder.rows) {
        final path =
            _safeRowEntityPath(targetRootFolder.absolutePath, row['directory']?.toString() ?? '');
        if (path == null) continue;
        if (p.equals(path, finalPath)) {
          hitRowId = row['id']?.toString() ?? '';
          break;
        }
      }
    }
    FileSystemEntityType type = FileSystemEntityType.notFound;
    try {
      type = FileSystemEntity.typeSync(finalPath, followLinks: false);
    } catch (_) {}
    // 先看目标已有行（含非 Pixiv 行）是否占用同名：有明确行 ID → 同名不同 ID；
    // 否则才归为未知实体占位。
    if (hitRowId != null) {
      reason = MergeReasonCode.targetSameNameDifferentId.wire;
      message = '目标 root 中已有行占用同一最终名（ID=$hitRowId，与源 ID 不同）；不覆盖、留源';
    } else if (type != FileSystemEntityType.notFound) {
      reason = MergeReasonCode.targetNameOccupied.wire;
      message = '目标路径已有实体（未知文件/目录/占用），不覆盖、不自动改名：$finalPath';
    } else {
      reason = null;
      message = null;
    }
    if (reason != null) {
      addConflict(rep, reason, message,
          targetFolderId: 'root',
          targetFolderName: targetRootFolder.name,
          targetPath: finalPath);
      groupFinalState[rep.id] = MergeItemState.conflict;
      groupReason[rep.id] = reason;
    }
  }

  // ---- 4. 文件夹映射（只为最终有 move 的源夹建目标夹） ----
  final folders = <MergeFolderPlan>[];
  final newFolderBySource = <String, MergeFolderPlan>{};
  final sourceFolderById = <String, PixivMergeReadOnlyFolder>{
    for (final f in sourceFolders) f.id: f,
  };
  int nextPosition = 0;
  for (final folder in targetFolders) {
    if (folder.position > nextPosition) nextPosition = folder.position;
  }
  nextPosition += 1;
  final targetExistingNamesLower = <String>{
    for (final folder in targetFolders) folder.name.toLowerCase(),
    for (final folder in targetFolders) folder.relativePath.toLowerCase(),
  };
  final rootSourceFolder = sourceFolderById['root'];
  folders.add(MergeFolderPlan(
    sourceFolderId: 'root',
    sourceName: rootSourceFolder?.name ?? 'root',
    targetFolderId: 'root',
    targetName: targetRootFolder.name,
    targetPath: '.',
    targetPosition: targetRootFolder.position,
    isNew: false,
    state: MergeFolderState.planned,
    createdByMerge: false,
    moveItemCount: plans.values
        .where((it) => it.state == MergeItemState.move && it.sourceFolderId == 'root')
        .length,
  ));

  for (final folder in sourceFolders) {
    if (folder.id == 'root') continue;
    final moveCount = plans.values
        .where((it) => it.state == MergeItemState.move && it.sourceFolderId == folder.id)
        .length;
    if (moveCount == 0) continue;
    final picked = _pickMergeFolderName(
      sourceName: folder.name,
      targetRootPath: normTo,
      existingNamesLower: targetExistingNamesLower,
    );
    if (picked.blocker != null) {
      rootBlockers.add(picked.blocker!);
      continue;
    }
    final name = picked.name!;
    final mapping = MergeFolderPlan(
      sourceFolderId: folder.id,
      sourceName: folder.name,
      targetFolderId: _uuid(),
      targetName: name,
      targetPath: name,
      targetPosition: nextPosition++,
      isNew: true,
      state: MergeFolderState.planned,
      createdByMerge: false,
      moveItemCount: moveCount,
    );
    newFolderBySource[folder.id] = mapping;
    folders.add(mapping);
    targetExistingNamesLower.add(name.toLowerCase());
  }

  // ---- 5. 组装最终 items / history 映射 ----
  final historyMappings = <MergeHistoryMapping>[];
  final finalPlans = <String, MergeItemPlan>{};
  final targetFolderIdBySource = <String, String>{
    'root': 'root',
    for (final entry in newFolderBySource.entries)
      entry.key: entry.value.targetFolderId,
  };
  final targetFolderNameBySource = <String, String>{
    'root': targetRootFolder.name,
    for (final entry in newFolderBySource.entries)
      entry.key: entry.value.targetName,
  };

  final groupNewTarget = <String, String>{};
  // 先确定每个 move 组的 newTarget（folderId 已知）；duplicate 已在上文确定。
  for (final entry in groupFinalState.entries) {
    if (entry.value != MergeItemState.move) continue;
    final workId = entry.key;
    final rep = groupRep[workId]!;
    final tfId = targetFolderIdBySource[rep.folder.id];
    if (tfId == null) continue;
    groupNewTarget[workId] = newTargetFor(tfId, workId);
  }

  for (final entry in plans.entries) {
    final item = entry.value;
    final workId = item.workId;
    final rep = groupRep[workId]!;
    final state = groupFinalState[workId] ?? item.state;
    if (state == MergeItemState.move) {
      final tfId = targetFolderIdBySource[rep.folder.id]!;
      final tfName = targetFolderNameBySource[rep.folder.id]!;
      final tfPath =
          rep.folder.id == 'root' ? normTo : p.join(normTo, tfName);
      final newTarget = newTargetFor(tfId, workId);
      groupNewTarget[workId] = newTarget;
      final updated = item.copyWith(
        state: MergeItemState.move,
        reason: MergeReasonCode.moved.wire,
        reasonMessage: MergeReasonCode.moved.message,
        targetFolderId: tfId,
        targetFolderName: tfName,
        targetName: rep.sourceName,
        targetPath: p.join(tfPath, rep.sourceName),
        newTarget: newTarget,
        historyStatus: MergeHistoryMapStatus.mapped,
        stage: MergeItemStage.planned,
      );
      finalPlans[entry.key] = updated;
      historyMappings.add(MergeHistoryMapping(
        oldTarget: oldTargetFor(rep),
        newTarget: newTarget,
        itemKey: rep.itemKey,
        workId: workId,
        sourceFolderId: rep.folder.id,
        targetFolderId: tfId,
      ));
    } else if (state == MergeItemState.duplicate) {
      // duplicate 已在 target-check 分支赋值（包括 targetPath/newTarget）。
      final updated = item.copyWith(
        state: MergeItemState.duplicate,
        reason: MergeReasonCode.duplicateInTarget.wire,
      );
      finalPlans[entry.key] = updated;
      if (updated.newTarget != null && entry.key == rep.itemKey) {
        historyMappings.add(MergeHistoryMapping(
          oldTarget: oldTargetFor(rep),
          newTarget: updated.newTarget!,
          itemKey: rep.itemKey,
          workId: workId,
          sourceFolderId: rep.folder.id,
          targetFolderId: updated.targetFolderId,
          isDuplicate: true,
        ));
      }
    } else {
      // conflict：以 rep 的最终 reason 统一（源重复副本跟着代表一起冲突）。
      final reason = groupReason[workId] ?? MergeReasonCode.unknown.wire;
      final base = item.state == MergeItemState.conflict ? item : item.copyWith(state: MergeItemState.conflict, reason: reason);
      final updated = base.copyWith(
        state: MergeItemState.conflict,
        reason: reason,
        historyStatus: MergeHistoryMapStatus.skipped,
        newTarget: null,
      );
      finalPlans[entry.key] = updated;
    }
  }

  // 源内同内容重复副本：代表最终 move/duplicate 时 → duplicate 映射同一 newTarget；
  // 代表 conflict → 跟着 conflict。
  for (final entry in groupSourceDuplicates.entries) {
    final workId = entry.key;
    final rep = groupRep[workId]!;
    final repFinal = finalPlans[rep.itemKey]!;
    for (final dup in entry.value) {
      final dupItem = baseItem(dup);
      if (repFinal.state == MergeItemState.move ||
          repFinal.state == MergeItemState.duplicate) {
        final newTarget = repFinal.newTarget ?? groupNewTarget[workId];
        final updated = dupItem.copyWith(
          state: MergeItemState.duplicate,
          reason: MergeReasonCode.duplicateInTarget.wire,
          reasonMessage: '源内同 ID 同内容重复副本；保留源原路径，不移动，历史映射到规范代表的同一新 target',
          targetFolderId: repFinal.targetFolderId,
          targetFolderName: repFinal.targetFolderName,
          targetName: repFinal.targetName,
          targetPath: repFinal.targetPath,
          targetRowId: workId,
          newTarget: newTarget,
          historyStatus: MergeHistoryMapStatus.mapped,
        );
        finalPlans[dup.itemKey] = updated;
        if (newTarget != null) {
          historyMappings.add(MergeHistoryMapping(
            oldTarget: oldTargetFor(dup),
            newTarget: newTarget,
            itemKey: dup.itemKey,
            workId: workId,
            sourceFolderId: dup.folder.id,
            targetFolderId: repFinal.targetFolderId,
            isDuplicate: true,
          ));
        }
      } else {
        final updated = dupItem.copyWith(
          state: MergeItemState.conflict,
          reason: repFinal.reason,
          reasonMessage: repFinal.reasonMessage ?? repFinal.displayReason,
          historyStatus: MergeHistoryMapStatus.skipped,
          newTarget: null,
        );
        finalPlans[dup.itemKey] = updated;
      }
    }
  }

  final orderedItems = finalPlans.values.toList()
    ..sort((a, b) => a.itemKey.compareTo(b.itemKey));
  historyMappings.sort((a, b) {
    final byOld = a.oldTarget.compareTo(b.oldTarget);
    return byOld != 0 ? byOld : a.newTarget.compareTo(b.newTarget);
  });

  // moveBytes 仅计最终 move 项真实复制字节（duplicate/conflict 不计）。
  var moveBytes = 0;
  for (final item in orderedItems) {
    if (item.state == MergeItemState.move) moveBytes += item.bytes;
  }
  final summary = MergeSummary.fromItems(
    orderedItems,
    moveBytes: moveBytes,
    safetyMargin: pixivMergeSafetyMarginBytes(moveBytes),
    estimatedRequired: pixivMergeEstimatedRequiredBytes(moveBytes),
  );

  // ---- 6. retainedItems（逐项；行项 + 未知顶层项） ----
  final retained = <MergeRetainedItem>[];
  void addRetained(MergeRetainedItem item) => retained.add(item);
  final managedExcluded = <String>[];

  Set<String> unknownExcludes = <String>{
    'download.db',
    'download.db-wal',
    'download.db-shm',
    'download.db-journal',
    '.nomedia',
    'download_queue.json',
  };
  void addUnknownForFolder(
      String side, PixivMergeReadOnlyFolder folder, Set<String> referenced) {
    final root = folder.absolutePath;
    List<FileSystemEntity> entries;
    try {
      entries = Directory(root).listSync(followLinks: false);
    } catch (_) {
      return;
    }
    for (final entity in entries) {
      final name = p.basename(entity.path);
      if (unknownExcludes.contains(name.toLowerCase())) {
        managedExcluded.add('$side:${_norm(entity.path)}');
        continue;
      }
      if (name.startsWith('.pixiv_merge_')) {
        managedExcluded.add('$side:${_norm(entity.path)}');
        continue;
      }
      final norm = _norm(entity.path);
      if (referenced.contains(norm)) continue;
      final type = FileSystemEntity.typeSync(norm, followLinks: false);
      final isDir = type == FileSystemEntityType.directory;
      int? bytes;
      if (type == FileSystemEntityType.file) {
        try {
          bytes = File(norm).lengthSync();
        } catch (_) {}
      }
      final readable = _entityAccessible(norm, isDirectory: isDir);
      addRetained(MergeRetainedItem(
        retainedKey: '$side:unknownEntry:${folder.id}:$norm',
        side: side == 'source' ? MergeSide.source : MergeSide.target,
        kind: MergeRetainedKind.unknownEntry,
        reason: side == 'source'
            ? MergeReasonCode.sourceUnknownEntryRetained.wire
            : MergeReasonCode.targetUnknownEntryRetained.wire,
        folderId: folder.id,
        folder: folder.id,
        sourcePath: side == 'source' ? norm : null,
        targetPath: side == 'target' ? norm : null,
        sourceExists: side == 'source' ? true : null,
        targetExists: side == 'target' ? true : null,
        sourceAccessible: side == 'source' ? readable : null,
        targetAccessible: side == 'target' ? readable : null,
        isDirectory: isDir,
        bytes: bytes,
        exportable: side == 'source' && readable,
      ));
    }
  }

  for (final row in sourceNonPixiv) {
    final path = row.entityPath ?? _safeRowEntityPath(row.folder.absolutePath, row.directory);
    final exists = path != null && FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.notFound;
    final type = path == null ? FileSystemEntityType.notFound : FileSystemEntity.typeSync(path, followLinks: false);
    final isDir = type == FileSystemEntityType.directory;
    int? bytes;
    if (exists && type == FileSystemEntityType.file) {
      try {
        bytes = File(path).lengthSync();
      } catch (_) {}
    }
    addRetained(MergeRetainedItem(
      retainedKey: 'source:nonPixivRow:${row.folder.id}:${row.id}',
      side: MergeSide.source,
      kind: MergeRetainedKind.nonPixivRow,
      reason: MergeReasonCode.sourceNonPixivRowRetained.wire,
      rowId: row.id,
      title: row.row['title']?.toString() ?? '',
      folderId: row.folder.id,
      folder: row.folder.id,
      sourcePath: path ?? p.join(row.folder.absolutePath, row.directory),
      sourceExists: exists,
      sourceAccessible: exists ? _entityAccessible(path, isDirectory: isDir) : false,
      isDirectory: exists ? isDir : null,
      bytes: bytes,
      exportable: false,
    ));
  }
  for (final folder in targetFolders) {
    for (final row in folder.rows) {
      final info = _TargetRow(folderIndex: 0, folder: folder, row: row);
      if (info.isPixiv) continue;
      final path = _safeRowEntityPath(folder.absolutePath, info.directory);
      final type = path == null ? FileSystemEntityType.notFound : FileSystemEntity.typeSync(path, followLinks: false);
      final exists = type != FileSystemEntityType.notFound;
      final isDir = type == FileSystemEntityType.directory;
      int? bytes;
      if (exists && type == FileSystemEntityType.file) {
        try {
          bytes = File(path!).lengthSync();
        } catch (_) {}
      }
      addRetained(MergeRetainedItem(
        retainedKey: 'target:nonPixivRow:${folder.id}:${info.id}',
        side: MergeSide.target,
        kind: MergeRetainedKind.nonPixivRow,
        reason: MergeReasonCode.targetNonPixivRowRetained.wire,
        rowId: info.id,
        title: row['title']?.toString() ?? '',
        folderId: folder.id,
        folder: folder.id,
        targetPath: path ?? p.join(folder.absolutePath, info.directory),
        targetExists: exists,
        targetAccessible: exists && path != null ? _entityAccessible(path, isDirectory: isDir) : false,
        isDirectory: exists ? isDir : null,
        bytes: bytes,
        exportable: false,
      ));
    }
  }

  // item-based retained（duplicate/conflict/unprocessed）先按当前分类生成。
  for (final item in orderedItems) {
    final r = _retainedForItem(item, sourceRoot: normFrom, targetRoot: normTo);
    if (r != null) addRetained(r);
  }

  for (final folder in sourceFolders) {
    addUnknownForFolder('source', folder, sourceNameRefs[folder.id] ?? <String>{});
  }
  for (final folder in targetFolders) {
    addUnknownForFolder('target', folder, targetNameRefs[folder.id] ?? <String>{});
  }

  final retainedCounts = MergeRetainedCounts.fromItems(retained);

  // ---- 7. 指纹（不含时间戳/mergeId/每次预检新 UUID/blockers/space） ----
  final fingerprint = _planFingerprint(
    sourceRoot: normFrom,
    targetRoot: normTo,
    sourceLibraryId: sourceLibraryId,
    targetLibraryId: targetLibraryId,
    sourceFolders: sourceFolders,
    targetFolders: targetFolders,
    folders: folders,
    items: orderedItems,
  );

  // ---- 8. 空间估算（只读；已知不足 → blocker；未知 → warning 不阻塞） ----
  MergeSpaceEstimate? space;
  final warnings = <String>[];
  try {
    space = await estimatePixivMergeSpace(
      summary.estimatedRequired,
      normTo,
      probe: env.options.spaceProbe,
    );
    if (space.blocksMerge) {
      rootBlockers.add(_blocker(
          'insufficientSpace',
          space.warning ?? '目标卷可用空间不足：需要 ${summary.estimatedRequired} bytes',
          paths: <String>[normTo]));
    } else if (space.unknown && space.warning != null) {
      warnings.add(space.warning!);
    }
  } catch (error) {
    warnings.add('空间估算失败（只警告，不把未知当充足）：$error');
  }

  final plan = MergePlan(
    sourceRoot: normFrom,
    targetRoot: normTo,
    sourceLibraryId: sourceLibraryId,
    targetLibraryId: targetLibraryId,
    fingerprint: fingerprint,
    folders: folders,
    items: orderedItems,
    historyMappings: historyMappings,
    retainedItems: retained,
    retainedCounts: retainedCounts,
    summary: summary,
    blockers: rootBlockers,
  );
  final fullManifests = <String, PixivEntityManifest>{
    for (final item in orderedItems)
      if (item.state == MergeItemState.move &&
          groupRep[item.workId]?.manifest != null)
        item.itemKey: groupRep[item.workId]!.manifest!,
  };
  return _PreflightDraft(
      plan: plan,
      space: space,
      warnings: warnings,
      manifests: fullManifests);
}

bool _entityAccessible(String path, {required bool isDirectory}) {
  try {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type == FileSystemEntityType.link) return false;
    if (type == FileSystemEntityType.directory) {
      Directory(path).listSync(followLinks: false).length;
      return true;
    }
    if (type == FileSystemEntityType.file) {
      final handle = File(path).openSync();
      handle.closeSync();
      return true;
    }
  } catch (_) {}
  return false;
}

MergeRetainedItem? _retainedForItem(
  MergeItemPlan item, {
  required String sourceRoot,
  required String targetRoot,
}) {
  final state = item.state;
  if (state != MergeItemState.duplicate &&
      state != MergeItemState.conflict &&
      state != MergeItemState.failed &&
      state != MergeItemState.unprocessed) {
    return null;
  }
  final kind = switch (state) {
    MergeItemState.duplicate => MergeRetainedKind.duplicate,
    MergeItemState.conflict => MergeRetainedKind.conflict,
    MergeItemState.failed => MergeRetainedKind.failed,
    MergeItemState.unprocessed => MergeRetainedKind.unprocessed,
    _ => MergeRetainedKind.conflict,
  };
  final sourcePath = item.sourcePath;
  final targetPath = item.targetPath;
  final sourceExists = sourcePath.isEmpty
      ? false
      : FileSystemEntity.typeSync(sourcePath, followLinks: false) !=
          FileSystemEntityType.notFound;
  final targetExists = targetPath == null || targetPath.isEmpty
      ? null
      : FileSystemEntity.typeSync(targetPath, followLinks: false) !=
          FileSystemEntityType.notFound;
  final sourceType = sourceExists
      ? FileSystemEntity.typeSync(sourcePath, followLinks: false)
      : FileSystemEntityType.notFound;
  final isDir = sourceType == FileSystemEntityType.directory;
  int? bytes;
  if (sourceExists && sourceType == FileSystemEntityType.file) {
    try {
      bytes = File(sourcePath).lengthSync();
    } catch (_) {}
  }
  final sourceAccessible = sourceExists && _entityAccessible(sourcePath, isDirectory: isDir);
  return MergeRetainedItem(
    retainedKey: 'source:${state.wire}:${item.itemKey}',
    side: MergeSide.source,
    kind: kind,
    reason: item.failedReason ?? item.reason,
    itemKey: item.itemKey,
    rowId: item.rowId,
    workId: item.workId,
    title: item.title.isEmpty ? null : item.title,
    folderId: item.sourceFolderId,
    folder: item.sourceFolderId,
    sourcePath: sourcePath,
    targetPath: targetPath,
    sourceExists: sourceExists,
    targetExists: targetExists,
    sourceAccessible: sourceAccessible,
    targetAccessible: targetExists == null
        ? null
        : _entityAccessible(targetPath!,
            isDirectory: FileSystemEntity.typeSync(targetPath, followLinks: false) ==
                FileSystemEntityType.directory),
    isDirectory: sourceExists ? isDir : null,
    bytes: bytes,
    exportable: sourceAccessible,
  );
}

// ---------------------------------------------------------------------------
// 文件夹命名（§7：确定性清洗/240 字节/后缀/重名）
// ---------------------------------------------------------------------------

class _FolderNamePick {
  const _FolderNamePick({this.name, this.blocker});
  final String? name;
  final MergeBlocker? blocker;
}

const int _kMergeFolderMaxBytes = 240;
const int _kMergeFolderMaxAttempts = 10000;

String _sanitizeFolderBase(String raw) {
  var value = raw.trim();
  value = value.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_');
  value = value.replaceAll(RegExp(r'^[\s.]+', multiLine: false), '');
  value = value.replaceAll(RegExp(r'[\s.]+$', multiLine: false), '');
  if (value.isEmpty || value == '.' || value == '..') value = '合并导入';
  final windowsReserved = RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\..*)?$',
    caseSensitive: false,
  ).hasMatch(value);
  final dbReserved = const <String>{
    'download.db',
    'download.db-wal',
    'download.db-shm',
    'download_queue.json',
  }.contains(value.toLowerCase());
  if (windowsReserved || dbReserved) {
    value = '${value}_';
    value = value.replaceAll(RegExp(r'^[\s.]+', multiLine: false), '');
    value = value.replaceAll(RegExp(r'[\s.]+$', multiLine: false), '');
    if (value.isEmpty || value == '.' || value == '..') value = '合并导入';
  }
  return value;
}

String _truncateUtf8Runes(String value, int budgetBytes) {
  if (budgetBytes <= 0) return '';
  final out = StringBuffer();
  var bytes = 0;
  for (final rune in value.runes) {
    final part = String.fromCharCode(rune);
    final partBytes = utf8.encode(part).length;
    if (bytes + partBytes > budgetBytes) break;
    bytes += partBytes;
    out.write(part);
  }
  var result = out.toString();
  result = result.replaceAll(RegExp(r'[\s.]+$', multiLine: false), '');
  return result;
}

String _mergeFolderSuffix(int attempt) =>
    attempt == 1 ? '（合并）' : '（合并 $attempt）';

_FolderNamePick _pickMergeFolderName({
  required String sourceName,
  required String targetRootPath,
  required Set<String> existingNamesLower,
}) {
  final originalBase = _sanitizeFolderBase(sourceName);
  for (var attempt = 1; attempt <= _kMergeFolderMaxAttempts; attempt++) {
    final suffix = _mergeFolderSuffix(attempt);
    final budget = _kMergeFolderMaxBytes - utf8.encode(suffix).length;
    if (budget <= 0) {
      return _FolderNamePick(
        blocker: _blocker('folderNameExhausted',
            '源文件夹 "$sourceName" 的重命名候选无法在 240 UTF-8 字节内保留完整后缀（后缀 "$suffix"）'),
      );
    }
    var base = _truncateUtf8Runes(originalBase, budget);
    if (base.isEmpty) base = _truncateUtf8Runes('合并导入', budget);
    final candidate = '$base$suffix';
    try {
      PixivLibrary.validateSegment(candidate);
    } catch (error) {
      return _FolderNamePick(
        blocker: _blocker(
            'folderNameInvalid',
            '源文件夹 "$sourceName" 的合并候选名 "$candidate" 不能通过 PixivLibrary.validateSegment：$error',
            paths: <String>[sourceName]),
      );
    }
    if (existingNamesLower.contains(candidate.toLowerCase())) continue;
    FileSystemEntityType type;
    try {
      type = FileSystemEntity.typeSync(p.join(targetRootPath, candidate),
          followLinks: false);
    } catch (_) {
      type = FileSystemEntityType.notFound;
    }
    if (type != FileSystemEntityType.notFound) continue;
    return _FolderNamePick(name: candidate);
  }
  return _FolderNamePick(
    blocker: _blocker(
        'folderNameExhausted',
        '源文件夹 "$sourceName" 到第 $_kMergeFolderMaxAttempts 次仍找不到可用的合并目标名（合并）/（合并 N）；整次预检阻塞，不进入执行'),
  );
}

String _planFingerprint({
  required String sourceRoot,
  required String targetRoot,
  required String sourceLibraryId,
  required String targetLibraryId,
  required List<PixivMergeReadOnlyFolder> sourceFolders,
  required List<PixivMergeReadOnlyFolder> targetFolders,
  required List<MergeFolderPlan> folders,
  required List<MergeItemPlan> items,
}) {
  // 新目标 folder 的 UUID 每次预检都不同：用稳定的 '@new:<sourceFolderId>'
  // 占位参与指纹；确认后 start 重新生成 UUID，不改变指纹。
  final newFolderBySource = <String, String>{
    for (final folder in folders)
      if (folder.isNew) folder.sourceFolderId: folder.targetFolderId,
  };
  String folderToken(String? targetFolderId, String sourceFolderId) {
    if (targetFolderId == null) return '';
    for (final entry in newFolderBySource.entries) {
      if (entry.value == targetFolderId) return '@new:${entry.key}';
    }
    return targetFolderId;
  }

  String normalizeNewTarget(MergeItemPlan item) {
    final value = item.newTarget;
    if (value == null) return '';
    final tf = item.targetFolderId;
    if (tf != null && newFolderBySource.containsValue(tf)) {
      return '${item.oldTarget ?? ''}|@new:${item.sourceFolderId}|${item.workId}';
    }
    return value;
  }

  Map<String, Object?> mapFolder(MergeFolderPlan f) => <String, Object?>{
        'sourceFolderId': f.sourceFolderId,
        'sourceName': f.sourceName,
        'targetFolderToken':
            f.isNew ? '@new:${f.sourceFolderId}' : f.targetFolderId,
        'targetName': f.targetName,
        'targetPath': f.targetPath,
        'targetPosition': f.targetPosition,
        'isNew': f.isNew,
        'moveItemCount': f.moveItemCount,
      };
  Map<String, Object?> mapItem(MergeItemPlan i) => <String, Object?>{
        'itemKey': i.itemKey,
        'workId': i.workId,
        'rowId': i.rowId,
        'title': i.title,
        'subtitle': i.subtitle,
        'sourceFolderId': i.sourceFolderId,
        'sourceFolderName': i.sourceFolderName,
        'sourceName': i.sourceName,
        'sourcePath': i.sourcePath,
        'sourceRow': i.sourceRow?.toJson(),
        'state': i.state.wire,
        'reason': i.reason,
        'form': i.form.wire,
        'bytes': i.bytes,
        'manifestDigest': i.manifestDigest,
        'targetFolderToken': folderToken(i.targetFolderId, i.sourceFolderId),
        'targetFolderName': i.targetFolderName,
        'targetName': i.targetName,
        'targetPath': i.targetPath,
        'targetRowId': i.targetRowId,
        'oldTarget': i.oldTarget,
        'newTargetToken': normalizeNewTarget(i),
        'historyStatus': i.historyStatus?.wire,
      };

  final canonical = <String, Object?>{
    'schema': 1,
    'sourceRoot': sourceRoot,
    'targetRoot': targetRoot,
    'sourceLibraryId': sourceLibraryId,
    'targetLibraryId': targetLibraryId,
    'sourceFolders': <Map<String, Object?>>[
      for (final f in sourceFolders)
        <String, Object?>{
          'id': f.id,
          'name': f.name,
          'path': f.relativePath,
          'position': f.position,
          'isDefault': f.isDefault,
        },
    ],
    'targetFolders': <Map<String, Object?>>[
      for (final f in targetFolders)
        <String, Object?>{
          'id': f.id,
          'name': f.name,
          'path': f.relativePath,
          'position': f.position,
          'isDefault': f.isDefault,
        },
    ],
    'folders': <Map<String, Object?>>[
      for (final f in folders) mapFolder(f),
    ],
    'items': <Map<String, Object?>>[
      for (final i in (items.toList()..sort((a, b) => a.itemKey.compareTo(b.itemKey))))
        mapItem(i),
    ],
  };
  return _sha256Hex(utf8.encode(jsonEncode(canonical)));
}

// ---------------------------------------------------------------------------
// 公开预检入口
// ---------------------------------------------------------------------------

/// 只读预检（计划 §5.5）。返回计划/blockers/summary/retainedItems/指纹/空间估算；
/// 不写任何盘（不建目录、不写 journal/roots/settings/DB、不写探针、不初始化库）。
Future<PixivLibraryMergePreflight> preflightPixivLibraryMerge({
  required String from,
  required String to,
  PixivLibraryMergeOptions? options,
}) async {
  ensurePixivLibraryMergeResumeHandlerRegistered();
  final env = _MergeEnv(options ?? const PixivLibraryMergeOptions());
  final draft = await _buildPreflight(env: env, from: from, to: to);
  return PixivLibraryMergePreflight(
    plan: draft.plan,
    space: draft.space,
    warnings: draft.warnings,
  );
}

// ===========================================================================
// 执行状态机（§8 / §11）
// ===========================================================================

/// 受控中止（探针失败/环境变化等）：写部分报告、保留 journal，不再继续。
class _MergeAbort implements Exception {
  _MergeAbort(this.code, this.message, {this.detail});

  final String code;
  final String message;
  final String? detail;

  @override
  String toString() => 'MergeAbort($code): $message';
}

class _MergeRunContext {
  _MergeRunContext({
    required this.env,
    required this.lease,
    required this.journal,
    required this.handle,
    this.fullManifests = const <String, PixivEntityManifest>{},
    this.isResume = false,
  })  : store = env.store,
        mergeId = journal.mergeId,
        sourceRoot = journal.sourceRoot,
        targetRoot = journal.targetRoot,
        startedAt = _nowMs();

  final _MergeEnv env;
  final MergeJournalStore store;
  final PixivLibraryMergeLease lease;
  final MigrationTaskHandle handle;
  final Map<String, PixivEntityManifest> fullManifests;
  final bool isResume;
  final String mergeId;
  final String sourceRoot;
  final String targetRoot;
  String get targetLibraryId => journal.targetLibraryId;
  final int startedAt;
  MergeJournal journal;

  int copiedBytes = 0;
  int completedMoves = 0;
  int moveCount = 0;
  int totalMoveBytes = 0;
  String appVersion = 'unknown';
  bool publishIncompleteStop = false;
  final List<String> errors = <String>[];
  int get elapsedMs => _nowMs() - startedAt;
}

Map<String, Object?> _stringKeyed(Object? raw) => <String, Object?>{
      if (raw is Map)
        for (final entry in raw.entries) entry.key.toString(): entry.value,
    };

MergeItemPlan? _findItem(MergeJournal journal, String itemKey) {
  for (final item in journal.items) {
    if (item.itemKey == itemKey) return item;
  }
  return null;
}

MergeFolderPlan? _findFolderByTargetId(MergeJournal journal, String? id) {
  if (id == null) return null;
  for (final folder in journal.folders) {
    if (folder.targetFolderId == id) return folder;
  }
  return null;
}

List<String> _moveOrderOf(MergeJournal journal) {
  final raw = journal.extra['moveOrder'];
  if (raw is List) {
    final keys = <String>[];
    for (final entry in raw) {
      if (entry is String && _findItem(journal, entry) != null) keys.add(entry);
    }
    if (keys.isNotEmpty) return keys;
  }
  return <String>[
    for (final item in journal.items)
      if (item.state == MergeItemState.move ||
          item.state == MergeItemState.success ||
          (item.state == MergeItemState.failed && item.stage != null) ||
          (item.state == MergeItemState.conflict &&
              item.stage != null &&
              item.reason != MergeReasonCode.duplicateInTarget.wire))
        item.itemKey,
  ];
}

Future<MergeJournal> _refreshJournal(_MergeRunContext ctx) async {
  final loaded = ctx.store.readJournal();
  if (loaded.isValid) return ctx.journal = loaded.journal!;
  throw _MergeAbort('journalUnreadable',
      '合并 journal 无法读取/已损坏，拒绝继续：${loaded.error ?? loaded.state.name}',
      detail: loaded.path);
}

Future<MergeJournal> _updateJournal(
  _MergeRunContext ctx,
  MergeJournal Function(MergeJournal current) transform,
) async {
  final updated =
      await _serialJournalMutation(() => ctx.store.updateJournal(transform));
  ctx.journal = updated;
  return updated;
}

Future<MergeItemPlan> _updateItem(
  _MergeRunContext ctx,
  String itemKey,
  MergeItemPlan Function(MergeItemPlan current) transform, {
  bool callHook = true,
}) async {
  MergeItemPlan? updated;
  await _updateJournal(ctx, (j) {
    final items = List<MergeItemPlan>.of(j.items);
    final index = items.indexWhere((item) => item.itemKey == itemKey);
    if (index < 0) {
      throw StateError('journal 中不存在 itemKey=$itemKey');
    }
    updated = transform(items[index]).copyWith(updatedAt: _nowMs());
    items[index] = updated!;
    return j.copyWith(items: items);
  });
  final result = updated!;
  if (callHook) {
    _hook('item:$itemKey:${result.stage?.wire ?? result.state.wire}');
  }
  return result;
}

Future<void> _setPhase(_MergeRunContext ctx, MergePhase phase) async {
  if (ctx.journal.phase == phase) return;
  await _updateJournal(ctx, (j) => j.copyWith(phase: phase));
}

List<Map<String, Object?>> _ownedRecords(MergeJournal journal, String key) {
  final raw = journal.ownedPaths[key];
  if (raw is List) {
    return <Map<String, Object?>>[
      for (final entry in raw)
        if (entry is Map) _stringKeyed(entry),
    ];
  }
  return const <Map<String, Object?>>[];
}

Future<void> _setOwnedRecords(
  _MergeRunContext ctx,
  String key,
  List<Map<String, Object?>> records,
) async {
  await _updateJournal(ctx, (j) {
    final owned = Map<String, Object?>.of(j.ownedPaths);
    owned[key] = records;
    return j.copyWith(ownedPaths: owned);
  });
}

Future<void> _setJournalExtra(
  _MergeRunContext ctx,
  String key,
  Object? value,
) async {
  await _updateJournal(ctx, (j) {
    return j.copyWith(extra: <String, Object?>{...j.extra, key: value});
  });
}

/// 本 journal 已登记的自有路径前缀（恢复重检时忽略扫描阻塞）。
List<String> _ownedPrefixes(MergeJournal journal) {
  final prefixes = <String>{};
  void addPath(Object? value) {
    final path = value?.toString().trim() ?? '';
    if (path.isNotEmpty) prefixes.add(_norm(path));
  }

  for (final key in <String>['probes', 'stagingItems', 'quarantines']) {
    for (final record in _ownedRecords(journal, key)) {
      final path = record['path']?.toString().trim() ?? '';
      addPath(path);
      if (key == 'quarantines') addPath(record['container']);
      if (key == 'quarantines' && path.isNotEmpty) {
        // 隔离文件位于 `.pixiv_merge_removed_<mergeId>/<workId>`：把隔离根也
        // 视为自有前缀，恢复重检才不会把空的隔离根当成未知残留。
        var cursor = path;
        for (var level = 0; level < 3; level++) {
          final parent = p.dirname(cursor);
          if (parent == cursor) break;
          if (p.basename(parent).startsWith('.pixiv_merge_removed_')) {
            addPath(parent);
            break;
          }
          cursor = parent;
        }
      }
    }
  }
  for (final key in <String>['stagingRoots']) {
    final raw = journal.ownedPaths[key];
    if (raw is List) {
      for (final entry in raw) {
        addPath(entry);
      }
    }
  }
  final rawCreated = journal.ownedPaths['createdFolders'];
  if (rawCreated is List) {
    for (final entry in rawCreated) {
      addPath(entry);
    }
  }
  return prefixes.toList();
}

MergeFolderPlan _copyFolder(
  MergeFolderPlan folder, {
  Object? state = _mergeFolderUnchanged,
  bool? createdByMerge,
  Object? error = _mergeFolderUnchanged,
}) {
  return MergeFolderPlan(
    sourceFolderId: folder.sourceFolderId,
    sourceName: folder.sourceName,
    targetFolderId: folder.targetFolderId,
    targetName: folder.targetName,
    targetPath: folder.targetPath,
    targetPosition: folder.targetPosition,
    isNew: folder.isNew,
    state: identical(state, _mergeFolderUnchanged)
        ? folder.state
        : state as MergeFolderState,
    createdByMerge: createdByMerge ?? folder.createdByMerge,
    moveItemCount: folder.moveItemCount,
    error: identical(error, _mergeFolderUnchanged)
        ? folder.error
        : error as String?,
  );
}

const Object _mergeFolderUnchanged = Object();

String? _targetFolderPathFor(_MergeRunContext ctx, MergeItemPlan item) {
  final folder = _findFolderByTargetId(ctx.journal, item.targetFolderId);
  if (folder == null) return null;
  // root→root 映射永远可用；新目标 folder 只有 state==created 才可写入。
  // 未成功创建的映射绝不能把路径交给 staging/复制/登记/源清理。
  if (!folder.isNew) return ctx.targetRoot;
  if (folder.state != MergeFolderState.created) return null;
  return p.join(ctx.targetRoot, folder.targetName);
}

String _sourceFolderPathFor(MergeItemPlan item) => p.dirname(_norm(item.sourcePath));

String _stagingRootPathFor(_MergeRunContext ctx, MergeItemPlan item) {
  final folderPath = _targetFolderPathFor(ctx, item);
  if (folderPath == null) {
    throw StateError('item ${item.itemKey} 的目标 folder 映射缺失');
  }
  return p.join(folderPath, '.pixiv_merge_staging_${ctx.mergeId}');
}

String _stagingItemDirFor(_MergeRunContext ctx, MergeItemPlan item) =>
    p.join(_stagingRootPathFor(ctx, item), pixivMergeItemKeyHash(item.itemKey));

String _stagingEntityPathFor(_MergeRunContext ctx, MergeItemPlan item) =>
    p.join(_stagingItemDirFor(ctx, item), item.targetName ?? item.sourceName ?? '');

/// 本项隔离容器：`<源folder>/.pixiv_merge_removed_<mergeId>/<workId>`。
/// B 的 `cleanupMergeQuarantineEntity` 以它为实体根删除；目录形态的容器本身
/// 就是改名后的目录；zip/单图形态把原名文件放进容器，保留扩展名/文件名，
/// 隔离后仍可用同一 manifest 语义复核（B 会递归删整个容器）。
String _quarantineContainerFor(_MergeRunContext ctx, MergeItemPlan item) =>
    p.join(_sourceFolderPathFor(item), '.pixiv_merge_removed_${ctx.mergeId}',
        item.workId);

String _quarantineEntityPathFor(_MergeRunContext ctx, MergeItemPlan item) {
  final container = _quarantineContainerFor(ctx, item);
  if (item.form == PixivForm.directory) return container;
  return p.join(container, item.targetName ?? item.sourceName ?? item.workId);
}

/// 隔离容器内容是否符合本 merge 的预期：
/// 目录形态：容器本身就是隔离目录（内部 manifest 由 verify 校验）；
/// zip/单图：容器目录内必须**恰好**只有预期文件名的普通文件，无任何外来项。
bool _quarantineContainerContainsOnlyExpected(
  _MergeRunContext ctx,
  MergeItemPlan item,
  String entityPath,
) {
  final container = _quarantineContainerFor(ctx, item);
  if (item.form == PixivForm.directory) {
    return _samePath(container, entityPath);
  }
  final type = FileSystemEntity.typeSync(container, followLinks: false);
  if (type != FileSystemEntityType.directory) return false;
  List<FileSystemEntity> entries;
  try {
    entries = Directory(container).listSync(followLinks: false);
  } catch (_) {
    return false;
  }
  if (entries.length != 1) return false;
  final entry = entries.single;
  if (p.basename(entry.path) != p.basename(entityPath)) return false;
  return FileSystemEntity.typeSync(entry.path, followLinks: false) ==
      FileSystemEntityType.file;
}

void _reportProgress(
  _MergeRunContext ctx,
  String stage, {
  String? currentEntry,
  int? currentEntryBytes,
  int? currentEntryTotalBytes,
  int? completed,
}) {
  ctx.handle.report(
    stage: stage,
    completed: completed ?? ctx.completedMoves,
    total: ctx.moveCount,
    currentEntry: currentEntry ?? '',
    unit: MigrationUnit.items,
    processedBytes: ctx.copiedBytes,
    totalBytes: ctx.totalMoveBytes,
    currentEntryBytes: currentEntryBytes ?? 0,
    currentEntryTotalBytes: currentEntryTotalBytes ?? 0,
  );
}

Future<void> _ensureManifests(_MergeRunContext ctx) async {
  final order = _moveOrderOf(ctx.journal);
  for (final itemKey in order) {
    final item = _findItem(ctx.journal, itemKey);
    if (item == null) continue;
    final existing = ctx.store.readManifest(ctx.mergeId, itemKey);
    if (existing == null) {
      final cached = ctx.fullManifests[itemKey];
      if (cached == null) {
        // 恢复路径：从源重算并核对计划摘要（源必须仍完整）。
        try {
          final rebuilt = await buildEntityManifest(item.sourcePath);
          final expectedDigest = item.manifestDigest ?? '';
          if (rebuilt.form != item.form ||
              rebuilt.canonicalDigest != expectedDigest) {
            throw StateError('源实体与计划 manifest 摘要不一致，不能继续');
          }
          await ctx.store.writeManifest(ctx.mergeId, itemKey, rebuilt);
        } catch (error) {
          throw _MergeAbort('manifestMissing',
              '缺少可用 manifest 且不能从源重建：$itemKey（$error）');
        }
      } else {
        await ctx.store.writeManifest(ctx.mergeId, itemKey, cached);
      }
    }
    final expectedPath = ctx.store.manifestPathFor(ctx.mergeId, itemKey);
    if (item.manifestFile != expectedPath) {
      await _updateItem(ctx, itemKey,
          (current) => current.copyWith(manifestFile: expectedPath),
          callHook: false);
    }
  }
  if (ctx.journal.extra['manifestsWritten'] != true) {
    await _setJournalExtra(ctx, 'manifestsWritten', true);
    _hook('manifests:written');
  }
}

// ---------------------------------------------------------------------------
// 写探针（§5.6/§10.3）：journal 已建立后才能创建；记录已登记路径
// ---------------------------------------------------------------------------

String _probeMarker(String mergeId, String side) =>
    'picakeep-merge-probe:$mergeId:$side';

Future<String?> _cleanupRecordedProbes(_MergeRunContext ctx) async {
  var errorMessage = <String>[];
  final records = List<Map<String, Object?>>.of(_ownedRecords(ctx.journal, 'probes'));
  for (final record in records) {
    final path = record['path']?.toString() ?? '';
    final state = record['state']?.toString() ?? 'pending';
    if (path.isEmpty) {
      await _setOwnedRecords(
          ctx,
          'probes',
          _ownedRecords(ctx.journal, 'probes')
              .where((r) => r['path'] != record['path'])
              .toList());
      continue;
    }
    FileSystemEntityType type = FileSystemEntityType.notFound;
    try {
      type = FileSystemEntity.typeSync(path, followLinks: false);
    } catch (error) {
      errorMessage.add('无法检查自有探针 $path：$error');
      continue;
    }
    if (type == FileSystemEntityType.notFound) {
      await _setOwnedRecords(
          ctx,
          'probes',
          _ownedRecords(ctx.journal, 'probes')
              .where((r) => r['path'] != record['path'])
              .toList());
      continue;
    }
    if (type != FileSystemEntityType.file) {
      errorMessage.add('自有探针路径被非普通文件占用，未删除：$path');
      continue;
    }
    final side = record['side']?.toString() ?? 'unknown';
    final expectedPath = p.join(
      side == 'target' ? ctx.targetRoot : ctx.sourceRoot,
      '.pixiv_merge_probe_${ctx.mergeId}',
    );
    if (!_samePath(path, expectedPath)) {
      errorMessage.add('journal 探针路径不是本 merge 的预期探针路径，未删除：$path');
      continue;
    }
    final marker = _probeMarker(ctx.mergeId, side);
    String content;
    try {
      content = await File(path).readAsString();
    } catch (error) {
      errorMessage.add('无法读取探针文件内容，未删除：$path（$error）');
      continue;
    }
    // 自有证据：完整 marker（已写入/created）或 pending 记录对应的空文件
    // （create 成功但 marker 尚未写入/落盘前崩溃）。state=created 但内容不是
    // marker（被外部改写/替换/清空）→ 不信任、不删除、不继续发布。
    final confirmedOwned = content == marker ||
        (content.isEmpty && state == 'pending');
    if (!confirmedOwned) {
      errorMessage.add(
          '同名探针文件内容无法证明为本 merge 自有探针（可能被外部替换/改写），未删除、不继续：$path');
      continue;
    }
    try {
      await File(path).delete();
      if (await File(path).exists()) {
        errorMessage.add('探针删除后仍存在：$path');
        continue;
      }
      await _setOwnedRecords(
          ctx,
          'probes',
          _ownedRecords(ctx.journal, 'probes')
              .where((r) => r['path'] != record['path'])
              .toList());
      _hook('probe:cleaned:$side');
    } catch (error) {
      errorMessage.add('清理自有探针失败 $path：$error');
    }
  }
  return errorMessage.isEmpty ? null : errorMessage.join('；');
}

Future<void> _runProbes(_MergeRunContext ctx) async {
  final cleanupError = await _cleanupRecordedProbes(ctx);
  if (cleanupError != null) {
    throw _MergeAbort('probeFailed', '清理上次遗留的自有写探针失败：$cleanupError');
  }
  if (ctx.journal.extra['probeDone'] == true) return;
  for (final side in <String>['source', 'target']) {
    final root = side == 'source' ? ctx.sourceRoot : ctx.targetRoot;
    final path = p.join(root, '.pixiv_merge_probe_${ctx.mergeId}');
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw _MergeAbort(
          'probeFailed', '写探针路径已被占用，不能用/删除外部对象：$path');
    }
    final records = List<Map<String, Object?>>.of(_ownedRecords(ctx.journal, 'probes'))
      ..add(<String, Object?>{
        'side': side,
        'path': path,
        'state': 'pending',
      });
    await _setOwnedRecords(ctx, 'probes', records);
    try {
      await File(path).create(exclusive: true);
    } catch (error) {
      // 创建失败：先撤掉本记录（外部同名对象不能被我们清理）。
      await _setOwnedRecords(
          ctx,
          'probes',
          _ownedRecords(ctx.journal, 'probes')
              .where((r) => r['path'] != path)
              .toList());
      throw _MergeAbort('probeFailed',
          '无法在 ${side == 'source' ? '源' : '目标'}根独占创建写探针（权限/空间/占用）：$path（$error）');
    }
    _hook('probe:createPending:$side');
    final marker = _probeMarker(ctx.mergeId, side);
    try {
      await File(path).writeAsString(marker, flush: true);
      final readBack = await File(path).readAsString();
      if (readBack != marker) {
        throw StateError('写探针回读内容不一致');
      }
    } catch (error) {
      if (error is PixivLibraryMergeSimulatedCrash) rethrow;
      throw _MergeAbort('probeFailed',
          '写探针 marker 写入/回读失败（保留现场，可显式恢复重试）：$path（$error）');
    }
    await _setOwnedRecords(
      ctx,
      'probes',
      [
        for (final r in _ownedRecords(ctx.journal, 'probes'))
          if (r['path'] == path)
            <String, Object?>{...r, 'state': 'created'}
          else
            r,
      ],
    );
    _hook('probe:created:$side');
    try {
      await File(path).delete();
      if (await File(path).exists()) {
        throw StateError('写探针删除后仍存在');
      }
    } catch (error) {
      if (error is PixivLibraryMergeSimulatedCrash) rethrow;
      throw _MergeAbort('probeFailed',
          '写探针清理失败（保留现场，可显式恢复重试）：$path（$error）');
    }
    await _setOwnedRecords(
        ctx,
        'probes',
        _ownedRecords(ctx.journal, 'probes')
            .where((r) => r['path'] != path)
            .toList());
    _hook('probe:cleaned:$side');
  }
  await _setJournalExtra(ctx, 'probeDone', true);
  _hook('probes:done');
}

// ---------------------------------------------------------------------------
// 目标新文件夹创建（§7）
// ---------------------------------------------------------------------------

Future<void> _ensureFolders(_MergeRunContext ctx) async {
  await _refreshJournal(ctx);
  if (ctx.journal.phase == MergePhase.prepared ||
      ctx.journal.phase == MergePhase.probing) {
    await _setPhase(ctx, MergePhase.folders);
  }
  _reportProgress(ctx, 'folders');
  final planned = <MergeFolderPlan>[
    for (final folder in ctx.journal.folders)
      if (folder.isNew && folder.state != MergeFolderState.created) folder,
  ];
  for (final folder in planned) {
    final attemptsRaw = ctx.journal.ownedPaths['folderAttempts'];
    final attempts = <String>[
      if (attemptsRaw is List)
        for (final e in attemptsRaw)
          if (e is String) e,
    ];
    final hadAttempt = attempts.contains(folder.sourceFolderId);
    if (!hadAttempt) {
      attempts.add(folder.sourceFolderId);
      await _updateJournal(ctx, (j) {
        final owned = Map<String, Object?>.of(j.ownedPaths);
        owned['folderAttempts'] = attempts;
        return j.copyWith(ownedPaths: owned);
      });
      _hook('folder:${folder.sourceFolderId}:intent');
    }
    MergeTargetFolderResult result;
    try {
      result = ensureMergeTargetFolder(
        targetRoot: ctx.targetRoot,
        targetLibraryId: ctx.targetLibraryId,
        folderId: folder.targetFolderId,
        name: folder.targetName,
        position: folder.targetPosition ?? 0,
        adoptExistingDirectory: hadAttempt,
      );
    } catch (error) {
      result = MergeTargetFolderResult(
        outcome: MergeTargetFolderOutcome.failed,
        folderId: folder.targetFolderId,
        folderPath: p.join(ctx.targetRoot, folder.targetName),
        errorCode: 'exception',
        message: error.toString(),
      );
    }
    if (result.ok) {
      await _updateJournal(ctx, (j) {
        final folders = <MergeFolderPlan>[
          for (final f in j.folders)
            if (f.sourceFolderId == folder.sourceFolderId)
              _copyFolder(
                f,
                state: MergeFolderState.created,
                createdByMerge: true,
                error: null,
              )
            else
              f,
        ];
        final owned = Map<String, Object?>.of(j.ownedPaths);
        final createdRaw = owned['createdFolders'];
        final created = <String>[
          if (createdRaw is List)
            for (final e in createdRaw)
              if (e is String) e,
        ];
        if (!created.contains(_norm(result.folderPath))) {
          created.add(_norm(result.folderPath));
        }
        owned['createdFolders'] = created;
        return j.copyWith(folders: folders, ownedPaths: owned);
      });
      _hook('folder:${folder.sourceFolderId}:${result.outcome.name}');
    } else {
      final message =
          '${result.errorCode ?? result.outcome.name}: ${result.message ?? '目标文件夹创建失败'}';
      ctx.errors.add('文件夹映射 ${folder.sourceFolderId} → ${folder.targetName} 创建失败：$message');
      await _updateJournal(ctx, (j) {
        final folders = <MergeFolderPlan>[
          for (final f in j.folders)
            if (f.sourceFolderId == folder.sourceFolderId)
              _copyFolder(f, state: MergeFolderState.failed, error: message)
            else
              f,
        ];
        return j.copyWith(folders: folders);
      });
      _hook('folder:${folder.sourceFolderId}:failed');
    }
  }
  if (ctx.journal.phase != MergePhase.history &&
      ctx.journal.phase != MergePhase.cutover) {
    await _setPhase(ctx, MergePhase.items);
  }
}

// ---------------------------------------------------------------------------
// item 失败/冲突标记与校验辅助
// ---------------------------------------------------------------------------

Future<MergeItemPlan> _markItemFailed(
  _MergeRunContext ctx,
  String itemKey, {
  required String reason,
  required String message,
  required MergeItemStage stage,
  bool retryable = true,
  String? errorText,
}) {
  return _updateItem(ctx, itemKey, (item) {
    return item.copyWith(
      state: MergeItemState.failed,
      reason: reason,
      reasonMessage: message,
      failedReason: reason,
      retryable: retryable,
      error: errorText ?? message,
      stage: stage,
      historyStatus: MergeHistoryMapStatus.skipped,
    );
  });
}

Future<MergeItemPlan> _markItemConflict(
  _MergeRunContext ctx,
  String itemKey, {
  required String reason,
  required String message,
}) {
  return _updateItem(ctx, itemKey, (item) {
    return item.copyWith(
      state: MergeItemState.conflict,
      reason: reason,
      reasonMessage: message,
      failedReason: null,
      retryable: false,
      error: null,
      stage: null,
      newTarget: null,
      historyStatus: MergeHistoryMapStatus.skipped,
    );
  });
}

Future<MergeItemPlan> _markPublishIncomplete(
  _MergeRunContext ctx,
  String itemKey, {
  required String finalPath,
  required String stagingPath,
  required String message,
}) {
  ctx.publishIncompleteStop = true;
  return _updateItem(ctx, itemKey, (item) {
    return item.copyWith(
      state: MergeItemState.failed,
      reason: MergeReasonCode.publishIncomplete.wire,
      reasonMessage: message,
      failedReason: MergeReasonCode.publishIncomplete.wire,
      retryable: false,
      error: message,
      finalPath: finalPath,
      stagingPath: stagingPath,
      handlingSteps: kPixivLibraryMergePublishIncompleteHandlingSteps,
      historyStatus: MergeHistoryMapStatus.skipped,
    );
  });
}

Future<bool> _verifyAtPath(String? path, PixivEntityManifest expected) async {
  if (path == null || path.isEmpty) return false;
  try {
    final result = await verifyMergeEntity(targetPath: path, expected: expected);
    return result.verified;
  } catch (_) {
    return false;
  }
}

Future<void> _writeStagedFileToFinal(String stagingFile, String finalFile) async {
  final input = File(stagingFile).openRead();
  final sink = File(finalFile).openWrite(mode: FileMode.writeOnly);
  try {
    await sink.addStream(input);
    await sink.flush();
  } finally {
    await sink.close();
  }
}

DownloadedItem? _downloadedItemFor(MergeItemPlan item) {
  final snapshot = item.sourceRow;
  if (snapshot == null) return null;
  return parseDownloadedItemRecordJson(
    snapshot.id,
    snapshot.json,
    directory: item.targetName,
  );
}

CoverIdentity? _coverIdentityForItem(MergeItemPlan item) {
  final downloaded = _downloadedItemFor(item);
  if (downloaded == null) return null;
  return downloadedCoverIdentity(downloaded) ??
      (item.targetPath == null ? null : localCoverIdentityForPath(item.targetPath!));
}

/// 封面 owner 的**持久读回**（不依赖进程内 `_localDisplays` 缓存，重启后也成立）：
/// (1) CoverLifecycleStore 中存在该 identity/sourceId 的来源记录；
/// (2) 持久 `local_displays` 把同一 sourceId 定位到目标 workPath 且 identity 一致。
/// 任一不可读/缺失/不一致 → false（调用方按失败处理，不切根）。
Future<bool> _coverPersistedReadbackOk(MergeItemPlan item) async {
  final identity = _coverIdentityForItem(item);
  final targetPath = item.targetPath;
  if (identity == null || targetPath == null || targetPath.isEmpty) return false;
  try {
    final store = await CoverLifecycleStore.forCurrentRoot();
    final record = await store.inspect(identity);
    if (record == null) return false;
    final sourceId = localCoverSourceId(identity, targetPath);
    final hasSource = record.sources.any((source) =>
        source.id == sourceId && source.locator.trim().isNotEmpty);
    if (!hasSource) return false;
    final identitiesDb =
        p.join(App.dataPath, 'cover_lifecycle', 'local_identities.db');
    if (!File(identitiesDb).existsSync()) return false;
    Database? db;
    try {
      db = sqlite3.open(identitiesDb, mode: OpenMode.readOnly);
      final rows = db.select(
        'SELECT identity, work_path FROM local_displays WHERE source_id=?',
        <Object?>[sourceId],
      );
      if (rows.length != 1) return false;
      final row = rows.single;
      final persistedIdentity = row['identity']?.toString() ?? '';
      final persistedWorkPath = row['work_path']?.toString() ?? '';
      if (persistedWorkPath.trim().isEmpty) return false;
      return persistedIdentity == identity.key &&
          p.equals(_norm(persistedWorkPath), _norm(targetPath));
    } catch (_) {
      return false;
    } finally {
      db?.dispose();
    }
  } catch (_) {
    return false;
  }
}

Future<LocalCoverRegistrationResult> _defaultCoverRegistrar(
  DownloadedItem item, {
  required String rootPath,
  required String directory,
}) {
  return LocalLibraryManager().registerDownloadedCoverForMerge(
    item,
    rootPath: rootPath,
    directory: directory,
  );
}

bool _numEq(num? a, num? b) {
  if (a == null || b == null) return a == null && b == null;
  return a == b;
}

bool _snapshotEq(MergeSourceRowSnapshot a, MergeSourceRowSnapshot b) {
  return a.id == b.id &&
      a.title == b.title &&
      a.subtitle == b.subtitle &&
      a.time == b.time &&
      a.directory == b.directory &&
      _numEq(a.size, b.size) &&
      a.json == b.json;
}

bool _targetRowMatches(_MergeRunContext ctx, MergeItemPlan item) {
  final folderPath = _targetFolderPathFor(ctx, item);
  final snapshot = item.sourceRow;
  final targetName = item.targetName;
  if (folderPath == null || snapshot == null || targetName == null) return false;
  final dbPath = p.join(folderPath, 'download.db');
  Database? db;
  try {
    db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    final rows = db.select(
      'SELECT id,title,subtitle,time,directory,size,json FROM download WHERE id=?',
      <Object?>[snapshot.id],
    );
    if (rows.length != 1) return false;
    final actual = MergeSourceRowSnapshot.fromRow(
        Map<String, Object?>.from(rows.first));
    final expected = mergeExpectedTargetRow(snapshot, targetName);
    return _snapshotEq(actual, expected);
  } catch (_) {
    return false;
  } finally {
    db?.dispose();
  }
}

/// 切根前的逐项独立重验（在 history 前与 cutover 前都调用）：
/// (a) 目标最终实体 manifest/整文件哈希仍等于源期望；(b) 目标 DB 行仍与预期
/// 快照一致；(c) 目标封面 owner/来源的持久登记仍指向目标 workPath。
/// 任一失败：该项转 failed/partial（不自动回滚/重写/覆盖），不进入 history/cutover。
/// 若上次已因本重验失败（state=failed & stage=sourceCleaned）而现在全部恢复，
/// 则重新认作 success（仅显式恢复时发生），供继续 history/cutover。
Future<List<String>> _verifySuccessBeforeCutover(
  _MergeRunContext ctx, {
  required String phaseLabel,
}) async {
  final failures = <String>[];
  await _refreshJournal(ctx);
  final items = List<MergeItemPlan>.of(ctx.journal.items);
  for (final item in items) {
    final isSuccess = item.state == MergeItemState.success;
    final isPostVerifyFailed = item.state == MergeItemState.failed &&
        item.stage == MergeItemStage.sourceCleaned;
    if (!isSuccess && !isPostVerifyFailed) continue;
    String? failure;
    var reason = MergeReasonCode.targetRowBroken.wire;
    try {
      final manifest = await _loadManifestForItem(ctx, item);
      if (!await _verifyAtPath(item.targetPath, manifest)) {
        failure = '目标最终实体缺失，或 manifest/整文件哈希与源期望不一致（外部改动）';
      }
    } catch (error) {
      if (error is PixivLibraryMergeSimulatedCrash) rethrow;
      failure = 'manifest 不可用，无法复核目标最终实体：$error';
    }
    if (failure == null && !_targetRowMatches(ctx, item)) {
      failure = '目标 DB 行的快照/字段与预期不一致（缺失或被外部改动）';
    }
    if (failure == null && !await _coverPersistedReadbackOk(item)) {
      failure = '目标封面 owner/来源登记读回不存在或不再指向目标';
      reason = MergeReasonCode.targetCoverRegistrationFailed.wire;
    }
    if (failure == null) {
      if (isPostVerifyFailed) {
        await _updateItem(
          ctx,
          item.itemKey,
          (i) => i.copyWith(
            state: MergeItemState.success,
            reason: MergeReasonCode.moved.wire,
            reasonMessage: MergeReasonCode.moved.message,
            failedReason: null,
            retryable: false,
            error: null,
            targetCoverStatus: MergeCoverStatus.registered,
            coverFailure: null,
            handlingSteps: null,
            historyStatus: MergeHistoryMapStatus.mapped,
          ),
          callHook: false,
        );
      }
      continue;
    }
    final message = '切根前逐项重验失败（$phaseLabel）：$failure；'
        '该项源已按原流程清理成功，不能自动回滚/重写/覆盖；'
        '请人工核对并修复目标后再次显式恢复（报告保留失败项，不切根）';
    await _updateItem(
      ctx,
      item.itemKey,
      (i) => i.copyWith(
        state: MergeItemState.failed,
        reason: reason,
        reasonMessage: message,
        failedReason: reason,
        retryable: false,
        error: message,
        stage: MergeItemStage.sourceCleaned,
        targetCoverStatus: reason == MergeReasonCode.targetCoverRegistrationFailed.wire
            ? MergeCoverStatus.failed
            : i.targetCoverStatus,
        coverFailure: reason == MergeReasonCode.targetCoverRegistrationFailed.wire
            ? failure
            : i.coverFailure,
        historyStatus: MergeHistoryMapStatus.skipped,
      ),
      callHook: false,
    );
    failures.add('${item.itemKey}: $failure');
  }
  if (failures.isNotEmpty) {
    ctx.errors.add('切根前逐项重验失败（$phaseLabel）：${failures.take(3).join('；')}');
  }
  return failures;
}

bool _containsAnyLink(String root) {
  final stack = <String>[root];
  final visited = <String>{};
  while (stack.isNotEmpty) {
    final current = stack.removeLast();
    if (!visited.add(_norm(current))) continue;
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) return true;
    if (type != FileSystemEntityType.directory) continue;
    List<FileSystemEntity> entries;
    try {
      entries = Directory(current).listSync(followLinks: false);
    } catch (_) {
      return true; // 不可读：不把它当可安全删除。
    }
    for (final entity in entries) {
      final childType = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (childType == FileSystemEntityType.link) return true;
      if (childType == FileSystemEntityType.directory) stack.add(entity.path);
    }
  }
  return false;
}

Future<void> _registerOwnedStaging(
    _MergeRunContext ctx, MergeItemPlan item) async {
  final root = _stagingRootPathFor(ctx, item);
  final dir = _stagingItemDirFor(ctx, item);
  await _updateJournal(ctx, (j) {
    final owned = Map<String, Object?>.of(j.ownedPaths);
    final roots = <String>[
      if (owned['stagingRoots'] is List)
        for (final e in owned['stagingRoots'] as List)
          if (e is String) e,
    ];
    if (!roots.contains(root)) roots.add(root);
    owned['stagingRoots'] = roots;
    final items = List<Map<String, Object?>>.of(_ownedRecords(j, 'stagingItems'));
    if (!items.any((e) => e['itemKey'] == item.itemKey)) {
      items.add(<String, Object?>{'itemKey': item.itemKey, 'path': dir});
    }
    owned['stagingItems'] = items;
    return j.copyWith(ownedPaths: owned);
  });
}

Future<void> _registerOwnedQuarantine(
    _MergeRunContext ctx, MergeItemPlan item, String path) async {
  final container = _quarantineContainerFor(ctx, item);
  await _updateJournal(ctx, (j) {
    final owned = Map<String, Object?>.of(j.ownedPaths);
    final items = List<Map<String, Object?>>.of(_ownedRecords(j, 'quarantines'));
    final existing = items.indexWhere((e) => e['itemKey'] == item.itemKey);
    final record = <String, Object?>{
      'itemKey': item.itemKey,
      'path': path,
      'container': container,
    };
    if (existing < 0) {
      items.add(record);
    } else {
      items[existing] = record;
    }
    owned['quarantines'] = items;
    return j.copyWith(ownedPaths: owned);
  });
}

Future<void> _unregisterOwnedItemPath(
  _MergeRunContext ctx,
  String key,
  String itemKey,
) async {
  await _updateJournal(ctx, (j) {
    final owned = Map<String, Object?>.of(j.ownedPaths);
    final records = _ownedRecords(j, key)
        .where((r) => r['itemKey'] != itemKey)
        .toList();
    owned[key] = records;
    return j.copyWith(ownedPaths: owned);
  });
}

/// 删除本 merge 为单项创建的 staging item（仅自有目录）；返回错误文本或 null。
Future<String?> _cleanupOwnStagingItem(
  _MergeRunContext ctx,
  MergeItemPlan item,
) async {
  final root = _stagingRootPathFor(ctx, item);
  final dir = _stagingItemDirFor(ctx, item);
  if (!p.isWithin(root, dir)) return 'staging item 路径不在本 merge 自有 staging 根内';
  final type = FileSystemEntity.typeSync(dir, followLinks: false);
  if (type != FileSystemEntityType.notFound) {
    if (type != FileSystemEntityType.directory) {
      return 'staging item 不是目录，未删除：$dir';
    }
    if (_containsAnyLink(dir)) {
      return 'staging item 内含链接，未删除：$dir';
    }
    try {
      await Directory(dir).delete(recursive: true);
    } catch (error) {
      return '删除自有 staging item 失败：$dir（$error）';
    }
  }
  // 只在空时删除 staging 根；绝不递归删别的项。
  try {
    final rootType = FileSystemEntity.typeSync(root, followLinks: false);
    if (rootType == FileSystemEntityType.directory &&
        Directory(root).listSync(followLinks: false).isEmpty) {
      await Directory(root).delete();
    }
  } catch (_) {
    // 根目录残留不影响单项清理结果（会作为 ownedResidualPaths 报告）。
  }
  await _unregisterOwnedItemPath(ctx, 'stagingItems', item.itemKey);
  try {
    final remains = FileSystemEntity.typeSync(root, followLinks: false) !=
        FileSystemEntityType.notFound;
    if (!remains) {
      await _updateJournal(ctx, (j) {
        final owned = Map<String, Object?>.of(j.ownedPaths);
        final roots = <String>[
          if (owned['stagingRoots'] is List)
            for (final e in owned['stagingRoots'] as List)
              if (e is String && e != root) e,
        ];
        owned['stagingRoots'] = roots;
        return j.copyWith(ownedPaths: owned);
      });
    }
  } catch (_) {}
  return null;
}

/// 源行快照不一致时，若可无覆盖还原：隔离实体完整且源原路径不存在 → 改名回原路径。
Future<bool> _restoreSourceIfSafe(
  _MergeRunContext ctx,
  MergeItemPlan item,
  PixivEntityManifest manifest,
) async {
  final quarantineEntity = _quarantineEntityPathFor(ctx, item);
  final sourcePath = item.sourcePath;
  try {
    if (FileSystemEntity.typeSync(sourcePath, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return false;
    }
    if (FileSystemEntity.typeSync(quarantineEntity, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return false;
    }
    if (!await _verifyAtPath(quarantineEntity, manifest)) return false;
    final type = FileSystemEntity.typeSync(quarantineEntity, followLinks: false);
    await retryWindowsRename(() async {
      if (type == FileSystemEntityType.directory) {
        await Directory(quarantineEntity).rename(sourcePath);
      } else if (type == FileSystemEntityType.file) {
        await File(quarantineEntity).rename(sourcePath);
      } else {
        throw StateError('隔离实体类型不支持还原：$type');
      }
    });
    final restored =
        FileSystemEntity.typeSync(sourcePath, followLinks: false) !=
            FileSystemEntityType.notFound;
    if (restored && type == FileSystemEntityType.file) {
      // 非目录形态隔离在自有容器目录里；还原后只删自己留下的空容器。
      final container = p.dirname(quarantineEntity);
      try {
        if (Directory(container).existsSync() &&
            Directory(container).listSync(followLinks: false).isEmpty) {
          await Directory(container).delete();
        }
      } catch (_) {}
      final outer = p.dirname(container);
      try {
        if (p.basename(outer).startsWith('.pixiv_merge_removed_') &&
            Directory(outer).existsSync() &&
            Directory(outer).listSync(followLinks: false).isEmpty) {
          await Directory(outer).delete();
        }
      } catch (_) {}
    }
    return restored;
  } catch (_) {
    return false;
  }
}

Future<void> _markStoppedRemaining(
  _MergeRunContext ctx,
  List<String> order,
) async {
  await _refreshJournal(ctx);
  for (final itemKey in order) {
    final item = _findItem(ctx.journal, itemKey);
    if (item == null) continue;
    if (item.state == MergeItemState.move &&
        (item.stage == null || item.stage == MergeItemStage.planned)) {
      await _updateItem(
        ctx,
        itemKey,
        (i) => i.copyWith(
          state: MergeItemState.unprocessed,
          reason: MergeReasonCode.stoppedByUser.wire,
          reasonMessage: MergeReasonCode.stoppedByUser.message,
          stage: null,
          failedReason: null,
          historyStatus: MergeHistoryMapStatus.skipped,
          retryable: false,
        ),
        callHook: false,
      );
    }
  }
  _hook('stop:marked');
}

void _computeProgressBase(_MergeRunContext ctx) {
  final order = _moveOrderOf(ctx.journal);
  ctx.moveCount = order.length;
  var bytes = 0;
  for (final key in order) {
    final item = _findItem(ctx.journal, key);
    if (item == null) continue;
    bytes += item.bytes;
  }
  ctx.totalMoveBytes = bytes;
  ctx.completedMoves = 0;
  ctx.copiedBytes = 0;
  for (final key in order) {
    final item = _findItem(ctx.journal, key);
    if (item == null) continue;
    if (item.state == MergeItemState.success) {
      ctx.completedMoves++;
      ctx.copiedBytes += item.bytes;
    } else if (item.state == MergeItemState.failed ||
        item.state == MergeItemState.conflict) {
      if (item.state == MergeItemState.conflict && item.stage == null) {
        // 预检 conflict 原本不在 moveOrder；这里是执行期转 conflict 的。
      }
      ctx.completedMoves++;
    }
  }
}

/// 恢复前清理：上次停止的 unprocessed→move；清掉执行期 conflict 项的自有 staging
/// （冲突源项不会导入，staging 只是证据；显式恢复时可安全清理自有副本）。
Future<void> _prepareResumeItems(_MergeRunContext ctx) async {
  await _refreshJournal(ctx);
  await _updateJournal(ctx, (j) {
    final items = <MergeItemPlan>[
      for (final item in j.items)
        if (item.state == MergeItemState.unprocessed &&
            item.reason == MergeReasonCode.stoppedByUser.wire)
          item.copyWith(
            state: MergeItemState.move,
            reason: MergeReasonCode.moved.wire,
            reasonMessage: MergeReasonCode.moved.message,
            stage: MergeItemStage.planned,
            failedReason: null,
            error: null,
            retryable: false,
            historyStatus: MergeHistoryMapStatus.mapped,
          )
        else
          item,
    ];
    return j.copyWith(items: items, stopRequested: false, partial: false);
  });
  final conflictItems = <MergeItemPlan>[
    for (final item in ctx.journal.items)
      if (item.state == MergeItemState.conflict) item,
  ];
  for (final item in conflictItems) {
    final owned = _ownedRecords(ctx.journal, 'stagingItems')
        .any((r) => r['itemKey'] == item.itemKey);
    if (!owned) continue;
    final cleanError = await _cleanupOwnStagingItem(ctx, item);
    if (cleanError != null) {
      ctx.errors.add('恢复时清理冲突项自有 staging 失败：$cleanError');
    }
  }
  _hook('resume:prepared');
}

Future<void> _processItems(_MergeRunContext ctx) async {
  await _refreshJournal(ctx);
  _computeProgressBase(ctx);
  final order = _moveOrderOf(ctx.journal);
  for (final itemKey in order) {
    await _refreshJournal(ctx);
    var item = _findItem(ctx.journal, itemKey);
    if (item == null) continue;
    if (item.state == MergeItemState.success ||
        item.state == MergeItemState.duplicate ||
        item.state == MergeItemState.conflict) {
      continue;
    }
    if (item.state == MergeItemState.unprocessed) continue;
    if (ctx.journal.stopRequested) {
      if (item.state == MergeItemState.failed) break;
      if (item.state == MergeItemState.move &&
          (item.stage == null || item.stage == MergeItemStage.planned)) {
        await _markStoppedRemaining(ctx, order);
        break;
      }
    }
    // 新目标文件夹未成功创建（或映射缺失）：其 move 项必须在任何目标写入前强制
    // failed，保留源行/源实体；不得产生 staging/子库写入，也不得继续后续项。
    final folder = _findFolderByTargetId(ctx.journal, item.targetFolderId);
    final folderUnavailable = folder == null ||
        (folder.isNew && folder.state != MergeFolderState.created);
    if (folderUnavailable) {
      final detail = folder == null
          ? '目标 folder 映射缺失（targetFolderId=${item.targetFolderId}）'
          : '目标新文件夹“${folder.targetName}”未成功创建（state=${folder.state.wire}）'
              '${folder.error == null ? '' : '：${folder.error}'}';
      final message = '目标新文件夹不可用，禁止对该项执行 staging/复制/发布/登记/源清理；'
          '源原路径与源行保留：$detail';
      if (!(item.state == MergeItemState.failed &&
          item.stage == MergeItemStage.planned &&
          item.failedReason == MergeReasonCode.targetRowRegisterFailed.wire &&
          item.error == message)) {
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(
            state: MergeItemState.failed,
            reason: MergeReasonCode.targetRowRegisterFailed.wire,
            reasonMessage: message,
            failedReason: MergeReasonCode.targetRowRegisterFailed.wire,
            retryable: true,
            error: message,
            stage: MergeItemStage.planned,
            historyStatus: MergeHistoryMapStatus.skipped,
          ),
          callHook: false,
        );
        _hook('item:$itemKey:folderUnavailable');
      }
      continue;
    }
    // 切根前逐项重验失败的项（stage==sourceCleaned）不进入普通重试；
    // 由 _verifySuccessBeforeCutover 在目标/行/封面修复后重新认作 success。
    if (item.state == MergeItemState.failed &&
        item.stage == MergeItemStage.sourceCleaned) {
      continue;
    }
    if (item.state != MergeItemState.failed) {
      item = await _updateItem(
        ctx,
        itemKey,
        (i) => i.copyWith(
          state: MergeItemState.move,
          reason: MergeReasonCode.moved.wire,
          reasonMessage: MergeReasonCode.moved.message,
          failedReason: null,
          error: null,
          retryable: false,
          historyStatus: MergeHistoryMapStatus.mapped,
        ),
        callHook: false,
      );
    }
    _reportProgress(ctx, 'items',
        currentEntry: item.title.isEmpty ? item.workId : item.title,
        currentEntryBytes: 0,
        currentEntryTotalBytes: item.bytes);
    await _processMoveItem(ctx, itemKey);
    final after = _findItem(ctx.journal, itemKey);
    if (after == null) break;
    if (after.state == MergeItemState.success) {
      ctx.completedMoves += 1;
      ctx.copiedBytes += after.bytes;
    } else if (after.state == MergeItemState.failed ||
        after.state == MergeItemState.conflict) {
      ctx.completedMoves += 1;
    }
    _reportProgress(ctx, 'items',
        currentEntry: after.title.isEmpty ? after.workId : after.title);
    if (after.state == MergeItemState.failed && after.isPublishIncomplete) {
      break;
    }
    await _refreshJournal(ctx);
    if (ctx.journal.stopRequested) {
      await _markStoppedRemaining(ctx, order);
      break;
    }
  }
  await _refreshJournal(ctx);
}

/// 单项状态机（§8.1/§8.2）。从 journal 当前 stage 幂等续跑。
Future<void> _processMoveItem(_MergeRunContext ctx, String itemKey) async {
  final found = _findItem(ctx.journal, itemKey);
  if (found == null) return;
  var item = found;
  PixivEntityManifest manifest;
  try {
    manifest = await _loadManifestForItem(ctx, item);
  } catch (error) {
    if (error is PixivLibraryMergeSimulatedCrash) rethrow;
    await _markItemFailed(
      ctx,
      itemKey,
      reason: MergeReasonCode.entityUnreadable.wire,
      message: 'manifest 不可用/与计划不一致：$error',
      stage: item.stage ?? MergeItemStage.planned,
      retryable: true,
    );
    return;
  }
  var stage = item.stage ?? MergeItemStage.planned;

  if (item.state == MergeItemState.failed) {
    if (item.isPublishIncomplete) {
      final targetFinal = item.targetPath;
      final finalType = targetFinal == null
          ? FileSystemEntityType.notFound
          : FileSystemEntity.typeSync(targetFinal, followLinks: false);
      final matches = finalType != FileSystemEntityType.notFound &&
          await _verifyAtPath(targetFinal, manifest);
      if (!matches && finalType != FileSystemEntityType.notFound) {
        // 半成品仍在现场且不完整：保持停止，绝不自动重写/删除/覆盖。
        ctx.publishIncompleteStop = true;
        return;
      }
      if (matches) {
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(
            state: MergeItemState.move,
            reason: MergeReasonCode.moved.wire,
            reasonMessage: MergeReasonCode.moved.message,
            failedReason: null,
            error: null,
            retryable: false,
            handlingSteps: null,
            stage: MergeItemStage.published,
            historyStatus: MergeHistoryMapStatus.mapped,
          ),
        );
        stage = MergeItemStage.published;
      } else {
        // 用户/维护方已把半成品移走（final 不存在）：这是再次显式恢复才允许的
        // 重试路径。以保留的源+staging 为基础，从 staging 复核/重新发布继续；
        // 不覆盖也不删除任何外部对象。
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(
            state: MergeItemState.move,
            reason: MergeReasonCode.moved.wire,
            reasonMessage: MergeReasonCode.moved.message,
            failedReason: null,
            error: null,
            retryable: false,
            handlingSteps: null,
            stage: MergeItemStage.stagingVerified,
            historyStatus: MergeHistoryMapStatus.mapped,
          ),
        );
        stage = MergeItemStage.stagingVerified;
      }
    } else {
      item = await _updateItem(
        ctx,
        itemKey,
        (i) => i.copyWith(
          state: MergeItemState.move,
          reason: MergeReasonCode.moved.wire,
          reasonMessage: MergeReasonCode.moved.message,
          failedReason: null,
          error: null,
          retryable: false,
          historyStatus: MergeHistoryMapStatus.mapped,
        ),
        callHook: false,
      );
      stage = item.stage ?? MergeItemStage.planned;
    }
  }

  final targetFolderPath = _targetFolderPathFor(ctx, item);
  final finalPath = item.targetPath;
  final targetName = item.targetName;
  if (targetFolderPath == null ||
      finalPath == null ||
      finalPath.isEmpty ||
      targetName == null ||
      targetName.isEmpty ||
      item.sourceRow == null) {
    await _markItemFailed(
      ctx,
      itemKey,
      reason: MergeReasonCode.pathInvalid.wire,
      message: 'journal 项缺少必要的目标 folder/最终路径/源行快照，拒绝继续',
      stage: stage,
      retryable: false,
    );
    return;
  }
  if (!_isContainedStrict(targetFolderPath, finalPath) ||
      p.basename(finalPath) != targetName) {
    await _markItemFailed(
      ctx,
      itemKey,
      reason: MergeReasonCode.pathInvalid.wire,
      message: '目标最终路径不在目标 folder 内或名字不一致：$finalPath',
      stage: stage,
      retryable: false,
    );
    return;
  }

  final stagingDir = _stagingItemDirFor(ctx, item);
  final stagingEntity = _stagingEntityPathFor(ctx, item);
  final quarantineEntity = _quarantineEntityPathFor(ctx, item);
  final sourceFolderPath = _sourceFolderPathFor(item);
  final workTitle = item.title.isEmpty ? item.workId : item.title;

  while (true) {
    switch (stage) {
      case MergeItemStage.planned:
      case MergeItemStage.stagingCopying:
        final preCleanError = await _cleanupOwnStagingItem(ctx, item);
        if (preCleanError != null) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.copyFailed.wire,
            message: '准备 staging 前清理旧自有副本失败：$preCleanError',
            stage: MergeItemStage.stagingCopying,
            retryable: true,
          );
          return;
        }
        await _registerOwnedStaging(ctx, item);
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(
            state: MergeItemState.move,
            stage: MergeItemStage.stagingCopying,
            reason: MergeReasonCode.moved.wire,
            reasonMessage: MergeReasonCode.moved.message,
            failedReason: null,
            error: null,
            retryable: false,
          ),
        );
        try {
          await Directory(stagingDir).create(recursive: true);
          _hook('item:$itemKey:stagingCopy');
          await copyMergeEntity(
            sourcePath: item.sourcePath,
            targetPath: stagingEntity,
            sourceManifest: manifest,
            onProgress: (progress) {
              _reportProgress(
                ctx,
                'items',
                currentEntry: workTitle,
                currentEntryBytes: progress.processedBytes,
                currentEntryTotalBytes: progress.totalBytes,
              );
            },
          );
        } catch (error) {
          if (error is PixivLibraryMergeSimulatedCrash) rethrow;
          final reason = error is PixivMergeContentException
              ? error.reason
              : error is PixivMergeWorkerException
                  ? error.reason
                  : MergeReasonCode.copyFailed.wire;
          await _markItemFailed(
            ctx,
            itemKey,
            reason: _knownReason(reason, fallback: MergeReasonCode.copyFailed.wire),
            message: '复制到 staging 失败：$error',
            stage: stage == MergeItemStage.planned
                ? MergeItemStage.stagingCopying
                : stage,
            retryable: true,
            errorText: error.toString(),
          );
          return;
        }
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(
            state: MergeItemState.move,
            stage: MergeItemStage.stagingCopied,
          ),
        );
        stage = MergeItemStage.stagingCopied;
        continue;

      case MergeItemStage.stagingCopied:
        MergeVerifyResult verification;
        try {
          _hook('item:$itemKey:stagingVerify');
          verification =
              await verifyMergeEntity(targetPath: stagingEntity, expected: manifest);
        } catch (error) {
          if (error is PixivLibraryMergeSimulatedCrash) rethrow;
          verification = MergeVerifyResult(
            verified: false,
            reason: MergeReasonCode.stagingVerifyFailed.wire,
            message: error.toString(),
          );
        }
        if (!verification.verified) {
          await _cleanupOwnStagingItem(ctx, item);
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.stagingVerifyFailed.wire,
            message: 'staging 独立校验与源期望不一致：'
                '${verification.message ?? verification.reason ?? ''}',
            stage: MergeItemStage.stagingCopying,
            retryable: true,
          );
          return;
        }
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(stage: MergeItemStage.stagingVerified),
        );
        stage = MergeItemStage.stagingVerified;
        continue;

      case MergeItemStage.stagingVerified:
        final existing = FileSystemEntity.typeSync(finalPath, followLinks: false);
        if (existing != FileSystemEntityType.notFound) {
          await _markItemConflict(
            ctx,
            itemKey,
            reason: MergeReasonCode.targetNameOccupiedAtPublish.wire,
            message: '发布前目标最终路径被占用（外部文件/目录），不覆盖、不删外部、留源：$finalPath',
          );
          return;
        }
        final stagingCheck =
            await verifyMergeEntity(targetPath: stagingEntity, expected: manifest);
        if (!stagingCheck.verified) {
          await _cleanupOwnStagingItem(ctx, item);
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.stagingVerifyFailed.wire,
            message: '发布前 staging 复核失败：'
                '${stagingCheck.message ?? stagingCheck.reason ?? ''}',
            stage: MergeItemStage.stagingCopying,
            retryable: true,
          );
          return;
        }
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(stage: MergeItemStage.publishIntended),
        );
        stage = MergeItemStage.publishIntended;
        continue;

      case MergeItemStage.publishIntended:
        final existingType =
            FileSystemEntity.typeSync(finalPath, followLinks: false);
        if (existingType != FileSystemEntityType.notFound) {
          final matches = await _verifyAtPath(finalPath, manifest);
          if (matches) {
            // 文件：独占创建已成功但崩溃在写 publishClaimed 前；
            // 目录：rename 已成功但崩溃在写 published 前。
            // final 完整==源 → 视为已发布继续登记，不把它当重复/未知。
            item = await _updateItem(
              ctx,
              itemKey,
              (i) => i.copyWith(stage: MergeItemStage.published),
            );
            stage = MergeItemStage.published;
            continue;
          }
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.publishIncomplete.wire,
            message: '已记录发布意图后目标路径存在与源期望不符的内容；不覆盖/不删除/不重写：$finalPath',
            stage: MergeItemStage.publishIntended,
            retryable: false,
          );
          await _updateItem(
            ctx,
            itemKey,
            (i) => i.copyWith(
              failedReason: MergeReasonCode.publishIncomplete.wire,
              finalPath: finalPath,
              stagingPath: stagingDir,
              handlingSteps: kPixivLibraryMergePublishIncompleteHandlingSteps,
            ),
          );
          ctx.publishIncompleteStop = true;
          return;
        }
        if (manifest.form == PixivForm.directory) {
          try {
            await retryWindowsRename(() async {
              await Directory(stagingEntity).rename(finalPath);
            });
          } catch (error) {
            if (error is PixivLibraryMergeSimulatedCrash) rethrow;
            if (FileSystemEntity.typeSync(finalPath, followLinks: false) !=
                FileSystemEntityType.notFound) {
              await _markItemConflict(
                ctx,
                itemKey,
                reason: MergeReasonCode.targetNameOccupiedAtPublish.wire,
                message: '目录发布 rename 失败且目标路径已被占用；不覆盖、不删外部、留源：$finalPath',
              );
              return;
            }
            await _markItemFailed(
              ctx,
              itemKey,
              reason: MergeReasonCode.copyFailed.wire,
              message: '目录发布 rename 失败（staging 保留，可恢复重试）：$error',
              stage: MergeItemStage.publishIntended,
              retryable: true,
              errorText: error.toString(),
            );
            return;
          }
          final verify =
              await verifyMergeEntity(targetPath: finalPath, expected: manifest);
          if (!verify.verified) {
            await _markItemFailed(
              ctx,
              itemKey,
              reason: MergeReasonCode.stagingVerifyFailed.wire,
              message: '目录发布后读回 manifest 不等于源期望；不登记、不删源：'
                  '${verify.message ?? verify.reason ?? ''}',
              stage: MergeItemStage.publishIntended,
              retryable: false,
            );
            return;
          }
          item = await _updateItem(
            ctx,
            itemKey,
            (i) => i.copyWith(stage: MergeItemStage.published),
          );
          stage = MergeItemStage.published;
          continue;
        }
        // 文件形态：必须先独占创建 final，绝不能 rename 覆盖。
        try {
          await File(finalPath).create(exclusive: true);
        } catch (error) {
          if (error is PixivLibraryMergeSimulatedCrash) rethrow;
          if (FileSystemEntity.typeSync(finalPath, followLinks: false) !=
              FileSystemEntityType.notFound) {
            await _markItemConflict(
              ctx,
              itemKey,
              reason: MergeReasonCode.targetNameOccupiedAtPublish.wire,
              message: '独占创建 final 失败：目标路径已有外部同名对象；不覆盖、不删外部、不登记、留源：$finalPath',
            );
            return;
          }
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.copyFailed.wire,
            message: '独占创建 final 失败（未发布，可重试）：$error',
            stage: MergeItemStage.publishIntended,
            retryable: true,
            errorText: error.toString(),
          );
          return;
        }
        _hook('item:$itemKey:publishAfterCreate');
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(stage: MergeItemStage.publishClaimed),
        );
        stage = MergeItemStage.publishClaimed;
        try {
          await _writeStagedFileToFinal(stagingEntity, finalPath);
          _hook('item:$itemKey:publishAfterWrite');
          final verify =
              await verifyMergeEntity(targetPath: finalPath, expected: manifest);
          if (!verify.verified) {
            throw StateError('发布后独立读回校验不一致：'
                '${verify.message ?? verify.reason ?? ''}');
          }
        } catch (error) {
          if (error is PixivLibraryMergeSimulatedCrash) rethrow;
          await _markPublishIncomplete(
            ctx,
            itemKey,
            finalPath: finalPath,
            stagingPath: stagingDir,
            message: 'publishClaimed 后写入/读回失败（含 ENOSPC/IO）；'
                '不登记成功、不删源、不切根，不自动重写/删除/覆盖 final：$error',
          );
          return;
        }
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(stage: MergeItemStage.published),
        );
        stage = MergeItemStage.published;
        continue;

      case MergeItemStage.publishClaimed:
        // 恢复路径：只复核 final；不得自动重写/删除/覆盖。
        if (manifest.form != PixivForm.directory &&
            await _verifyAtPath(finalPath, manifest)) {
          item = await _updateItem(
            ctx,
            itemKey,
            (i) => i.copyWith(
              state: MergeItemState.move,
              failedReason: null,
              error: null,
              handlingSteps: null,
              stage: MergeItemStage.published,
            ),
          );
          stage = MergeItemStage.published;
          continue;
        }
        await _markPublishIncomplete(
          ctx,
          itemKey,
          finalPath: finalPath,
          stagingPath: stagingDir,
          message: 'publishClaimed 后恢复：final 的 manifest/整文件哈希未完整等于源期望；'
              '保持停止，不自动重写/删除/覆盖，等人工保留或移走半成品后再显式恢复',
        );
        return;

      case MergeItemStage.published:
        if (!await _verifyAtPath(finalPath, manifest)) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.targetRowBroken.wire,
            message: '已发布目标实体被外部改动/缺失，不覆盖/不登记/不删源：$finalPath',
            stage: MergeItemStage.published,
            retryable: false,
          );
          return;
        }
        final stagingCleanError = await _cleanupOwnStagingItem(ctx, item);
        if (stagingCleanError != null) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.cleanupPending.wire,
            message: '清理自有 staging 失败（可恢复重试）：$stagingCleanError',
            stage: MergeItemStage.published,
            retryable: true,
          );
          return;
        }
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(
            stage: MergeItemStage.targetRegisterIntended,
            targetCoverStatus: MergeCoverStatus.pending,
          ),
        );
        stage = MergeItemStage.targetRegisterIntended;
        continue;

      case MergeItemStage.targetRegisterIntended:
        if (!await _verifyAtPath(finalPath, manifest)) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.targetRowBroken.wire,
            message: '目标登记前复核 final 失败（缺失/外部改动）；不登记、不删源',
            stage: MergeItemStage.targetRegisterIntended,
            retryable: true,
          );
          return;
        }
        MergeTargetRowWriteResult rowResult;
        try {
          _hook('item:$itemKey:targetRegister');
          rowResult = registerMergeTargetDownloadRow(
            targetFolderPath: targetFolderPath,
            sourceRow: item.sourceRow!,
            targetDirectory: targetName,
          );
        } catch (error) {
          if (error is PixivLibraryMergeSimulatedCrash) rethrow;
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.targetRowRegisterFailed.wire,
            message: '目标 download 行登记异常（事务已回滚，可重试）：$error',
            stage: MergeItemStage.targetRegisterIntended,
            retryable: true,
            errorText: error.toString(),
          );
          return;
        }
        if (!rowResult.ok) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.targetRowRegisterFailed.wire,
            message: '目标 download 行未登记成功（不覆盖、不删源）：'
                '${rowResult.error ?? rowResult.outcome.name}',
            stage: MergeItemStage.targetRegisterIntended,
            retryable: true,
          );
          return;
        }
        _hook('item:$itemKey:targetRegisterAfterInsert');
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(
            stage: MergeItemStage.targetRegistered,
            targetRowId: i.workId,
            targetRowDigest: rowResult.targetRowDigest ?? i.targetRowDigest,
          ),
        );
        stage = MergeItemStage.targetRegistered;
        continue;

      case MergeItemStage.targetRegistered:
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(
            stage: MergeItemStage.coverRegisterIntended,
            targetCoverStatus: MergeCoverStatus.pending,
            coverFailure: null,
          ),
        );
        stage = MergeItemStage.coverRegisterIntended;
        continue;

      case MergeItemStage.coverRegisterIntended:
        var failure = '';
        var registered = false;
        try {
          final downloaded = _downloadedItemFor(item);
          if (downloaded == null) {
            failure = '源行 json 无法解析为下载条目，不能严格登记封面';
          } else {
            final registrar =
                ctx.env.options.coverRegistrar ?? _defaultCoverRegistrar;
            final coverResult = await registrar(
              downloaded,
              rootPath: targetFolderPath,
              directory: targetName,
            );
            if (!coverResult.ok) {
              failure = coverResult.reason ?? '封面登记失败';
            } else {
              final identity = coverResult.identity ??
                  downloadedCoverIdentity(downloaded) ??
                  localCoverIdentityForPath(finalPath);
              final workPath = coverResult.workPath ?? finalPath;
              if (!_samePath(workPath, finalPath) ||
                  !isLocalCoverSourceRegistered(identity, finalPath)) {
                failure = '封面登记后读回不存在或 workPath 不一致';
              } else {
                registered = true;
              }
            }
          }
        } catch (error) {
          if (error is PixivLibraryMergeSimulatedCrash) rethrow;
          failure = '封面登记异常：$error';
        }
        if (!registered) {
          await _updateItem(
            ctx,
            itemKey,
            (i) => i.copyWith(
              state: MergeItemState.failed,
              reason: MergeReasonCode.targetCoverRegistrationFailed.wire,
              reasonMessage: '目标封面严格登记/读回失败；项失败、目标行不回滚、源不删、不切根：$failure',
              failedReason: MergeReasonCode.targetCoverRegistrationFailed.wire,
              retryable: true,
              error: failure,
              targetCoverStatus: MergeCoverStatus.failed,
              coverFailure: failure,
              stage: MergeItemStage.coverRegisterIntended,
              historyStatus: MergeHistoryMapStatus.skipped,
            ),
          );
          return;
        }
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(
            state: MergeItemState.move,
            reason: MergeReasonCode.moved.wire,
            reasonMessage: MergeReasonCode.moved.message,
            failedReason: null,
            error: null,
            stage: MergeItemStage.coverRegistered,
            targetCoverStatus: MergeCoverStatus.registered,
            coverFailure: null,
            historyStatus: MergeHistoryMapStatus.mapped,
          ),
        );
        stage = MergeItemStage.coverRegistered;
        continue;

      case MergeItemStage.coverRegistered:
        if (!await _verifyAtPath(finalPath, manifest) ||
            !_targetRowMatches(ctx, item)) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.targetRowBroken.wire,
            message: '源清理前复核失败：目标实体或目标登记行已缺失/被外部改动；不删源',
            stage: MergeItemStage.coverRegistered,
            retryable: true,
          );
          return;
        }
        if (!await _coverPersistedReadbackOk(item)) {
          await _updateItem(
            ctx,
            itemKey,
            (i) => i.copyWith(
              state: MergeItemState.failed,
              reason: MergeReasonCode.targetCoverRegistrationFailed.wire,
              reasonMessage: '源清理前封面读回不存在；只重试封面、不删源/不删行',
              failedReason: MergeReasonCode.targetCoverRegistrationFailed.wire,
              retryable: true,
              targetCoverStatus: MergeCoverStatus.failed,
              stage: MergeItemStage.coverRegisterIntended,
              historyStatus: MergeHistoryMapStatus.skipped,
            ),
          );
          return;
        }
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(stage: MergeItemStage.sourceQuarantineIntended),
        );
        stage = MergeItemStage.sourceQuarantineIntended;
        continue;

      case MergeItemStage.sourceQuarantineIntended:
        final sourceType =
            FileSystemEntity.typeSync(item.sourcePath, followLinks: false);
        final quarantineContainer = _quarantineContainerFor(ctx, item);
        final quarantineType =
            FileSystemEntity.typeSync(quarantineEntity, followLinks: false);
        final quarantineContainerType =
            FileSystemEntity.typeSync(quarantineContainer, followLinks: false);
        if (sourceType == FileSystemEntityType.notFound &&
            quarantineType != FileSystemEntityType.notFound) {
          if (await _verifyAtPath(quarantineEntity, manifest)) {
            await _registerOwnedQuarantine(ctx, item, quarantineEntity);
            item = await _updateItem(
              ctx,
              itemKey,
              (i) => i.copyWith(stage: MergeItemStage.sourceQuarantined),
            );
            stage = MergeItemStage.sourceQuarantined;
            continue;
          }
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.sourceChanged.wire,
            message: '源原路径不存在、隔离路径内容与计划不一致；不覆盖、不删除，报告现场：$quarantineEntity',
            stage: MergeItemStage.sourceQuarantineIntended,
            retryable: false,
          );
          return;
        }
        if (sourceType == FileSystemEntityType.notFound) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.sourceChanged.wire,
            message: '源实体在清理前消失（外部改动）；目标已提交副本保留，不切根：${item.sourcePath}',
            stage: MergeItemStage.sourceQuarantineIntended,
            retryable: false,
          );
          return;
        }
        if (quarantineType != FileSystemEntityType.notFound) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.sourceChanged.wire,
            message: '隔离路径已存在同名对象，拒绝覆盖；源仍保留：$quarantineEntity',
            stage: MergeItemStage.sourceQuarantineIntended,
            retryable: false,
          );
          return;
        }
        if (quarantineContainerType != FileSystemEntityType.notFound) {
          final recordedOwnedContainer =
              _ownedRecords(ctx.journal, 'quarantines').any((r) =>
                  r['itemKey'] == item.itemKey &&
                  _samePath(r['container']?.toString() ?? '', quarantineContainer));
          final containerIsDirectory =
              quarantineContainerType == FileSystemEntityType.directory;
          if (manifest.form == PixivForm.directory ||
              !containerIsDirectory ||
              !recordedOwnedContainer) {
            await _markItemFailed(
              ctx,
              itemKey,
              reason: MergeReasonCode.sourceChanged.wire,
              message: '隔离容器已存在但不是本 merge 记录的自有文件容器（或类型不符），拒绝覆盖；源仍保留：$quarantineContainer',
              stage: MergeItemStage.sourceQuarantineIntended,
              retryable: false,
            );
            return;
          }
          // 文件形态：上次 create 容器后/rename 前崩溃或 rename 暂时失败时，
          // 容器可能是我们记录的自有空目录。只允许空目录继续 rename；
          // 任何非预期/外来内容 → 保守停止、不删除外部、不覆盖。
          List<FileSystemEntity> existingChildren;
          try {
            existingChildren =
                Directory(quarantineContainer).listSync(followLinks: false);
          } catch (error) {
            await _markItemFailed(
              ctx,
              itemKey,
              reason: MergeReasonCode.sourceChanged.wire,
              message: '无法检查隔离容器内容，拒绝继续 rename/不覆盖：$quarantineContainer（$error）',
              stage: MergeItemStage.sourceQuarantineIntended,
              retryable: false,
            );
            return;
          }
          if (existingChildren.isNotEmpty) {
            await _markItemFailed(
              ctx,
              itemKey,
              reason: MergeReasonCode.sourceChanged.wire,
              message: '隔离容器内有非预期/外来内容，保守停止：不删除外部、不覆盖、不删源；源仍保留：$quarantineContainer',
              stage: MergeItemStage.sourceQuarantineIntended,
              retryable: false,
            );
            return;
          }
        }
        if (!await _verifyAtPath(item.sourcePath, manifest)) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.sourceChanged.wire,
            message: '源实体在复制后被外部改变（manifest 与计划不一致）；不隔离/不删源、不切根',
            stage: MergeItemStage.sourceQuarantineIntended,
            retryable: false,
          );
          return;
        }
        if (!_isContainedStrict(sourceFolderPath, quarantineEntity) ||
            !_isContainedStrict(sourceFolderPath, quarantineContainer)) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.pathInvalid.wire,
            message: '隔离路径不在源 folder 内，拒绝改名：$quarantineEntity',
            stage: MergeItemStage.sourceQuarantineIntended,
            retryable: false,
          );
          return;
        }
        await _registerOwnedQuarantine(ctx, item, quarantineEntity);
        try {
          if (manifest.form == PixivForm.directory) {
            await Directory(p.dirname(quarantineContainer)).create(recursive: true);
            _hook('item:$itemKey:sourceQuarantineBeforeRename');
            await retryWindowsRename(() async {
              await Directory(item.sourcePath).rename(quarantineContainer);
            });
          } else {
            await Directory(quarantineContainer).create(recursive: true);
            _hook('item:$itemKey:sourceQuarantineContainerCreated');
            await retryWindowsRename(() async {
              _hook('item:$itemKey:sourceQuarantineBeforeRename');
              await File(item.sourcePath).rename(quarantineEntity);
            });
          }
        } catch (error) {
          if (error is PixivLibraryMergeSimulatedCrash) rethrow;
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.sourceChanged.wire,
            message: '源实体隔离改名失败（不删源/不覆盖，可恢复重试）：$error',
            stage: MergeItemStage.sourceQuarantineIntended,
            retryable: true,
            errorText: error.toString(),
          );
          return;
        }
        _hook('item:$itemKey:sourceQuarantineRenamed');
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(stage: MergeItemStage.sourceQuarantined),
        );
        stage = MergeItemStage.sourceQuarantined;
        continue;

      case MergeItemStage.sourceQuarantined:
        if (FileSystemEntity.typeSync(item.sourcePath, followLinks: false) !=
            FileSystemEntityType.notFound) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.sourceChanged.wire,
            message: '源原路径在隔离后重新出现（外部改动），不删行/不删任何对象：${item.sourcePath}',
            stage: MergeItemStage.sourceQuarantined,
            retryable: false,
          );
          return;
        }
        if (!await _verifyAtPath(quarantineEntity, manifest)) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.sourceChanged.wire,
            message: '隔离实体缺失或 manifest 与计划不一致；不删源行/不切根：$quarantineEntity',
            stage: MergeItemStage.sourceQuarantined,
            retryable: false,
          );
          return;
        }
        if (!_quarantineContainerContainsOnlyExpected(
            ctx, item, quarantineEntity)) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.sourceChanged.wire,
            message: '隔离容器内存在非预期内容（不是本 merge 的隔离实体），保守停止：不删源行、不清理、不切根：${_quarantineContainerFor(ctx, item)}',
            stage: MergeItemStage.sourceQuarantined,
            retryable: false,
          );
          return;
        }
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(stage: MergeItemStage.sourceRowDeleteIntended),
        );
        stage = MergeItemStage.sourceRowDeleteIntended;
        continue;

      case MergeItemStage.sourceRowDeleteIntended:
        // 删行前强制隔离实体仍存在且完整、源原路径仍不存在：防止“已还原回源
        // 原路径但 state 仍失败/旧 journal stage=sourceRowDeleteIntended”时误删
        // 源行造成目标+源原路径双份成功假象。
        if (FileSystemEntity.typeSync(item.sourcePath, followLinks: false) !=
                FileSystemEntityType.notFound ||
            !await _verifyAtPath(quarantineEntity, manifest)) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.sourceChanged.wire,
            message: '删行前复核失败：源原路径已重新存在，或隔离实体缺失/与计划不一致；'
                '拒绝删除源行，回退到隔离阶段等待显式恢复（不删/不覆盖任何对象）：'
                '源=${item.sourcePath} 隔离=$quarantineEntity',
            stage: MergeItemStage.sourceQuarantineIntended,
            retryable: true,
          );
          return;
        }
        MergeSourceRowDeleteResult deleteResult;
        try {
          deleteResult = deleteMergeSourceDownloadRow(
            sourceFolderPath: sourceFolderPath,
            expectedRow: item.sourceRow!,
          );
        } catch (error) {
          if (error is PixivLibraryMergeSimulatedCrash) rethrow;
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.cleanupPending.wire,
            message: '删除源 download 行异常（未删行/可重试）：$error',
            stage: MergeItemStage.sourceRowDeleteIntended,
            retryable: true,
            errorText: error.toString(),
          );
          return;
        }
        if (deleteResult.ok) {
          _hook('item:$itemKey:sourceRowDeletedInDb');
          item = await _updateItem(
            ctx,
            itemKey,
            (i) => i.copyWith(stage: MergeItemStage.sourceRowDeleted),
          );
          stage = MergeItemStage.sourceRowDeleted;
          continue;
        }
        if (deleteResult.outcome == MergeSourceRowDeleteOutcome.snapshotMismatch) {
          final restored = await _restoreSourceIfSafe(ctx, item, manifest);
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.sourceChanged.wire,
            message: '源行与计划快照不一致，拒绝删除；'
                '${restored ? '已把隔离实体无覆盖改名回源原路径' : '隔离实体保留在隔离路径/还原未成功，未覆盖任何对象'}；'
                '原路径=${item.sourcePath} 隔离路径=$quarantineEntity',
            // 已还原回源原路径时必须回退到隔离阶段：后续恢复先重新隔离，
            // 绝不能在源实体留在原路径时仅凭行又匹配就删行成功。
            stage: restored
                ? MergeItemStage.sourceQuarantineIntended
                : MergeItemStage.sourceRowDeleteIntended,
            retryable: true,
          );
          return;
        }
        await _markItemFailed(
          ctx,
          itemKey,
          reason: MergeReasonCode.cleanupPending.wire,
          message: '删除源 download 行失败（事务回滚，源保留）：'
              '${deleteResult.error ?? deleteResult.outcome.name}',
          stage: MergeItemStage.sourceRowDeleteIntended,
          retryable: true,
        );
        return;

      case MergeItemStage.sourceRowDeleted:
        item = await _updateItem(
          ctx,
          itemKey,
          (i) => i.copyWith(stage: MergeItemStage.sourceCleanupIntended),
        );
        stage = MergeItemStage.sourceCleanupIntended;
        continue;

      case MergeItemStage.sourceCleanupIntended:
        if (!_quarantineContainerContainsOnlyExpected(
            ctx, item, quarantineEntity)) {
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.cleanupPending.wire,
            message: '清理前发现隔离容器含非预期内容，拒绝递归清理、不删除任何外部对象：${_quarantineContainerFor(ctx, item)}',
            stage: MergeItemStage.sourceCleanupIntended,
            retryable: false,
          );
          return;
        }
        MergeQuarantineCleanupResult cleanupResult;
        try {
          cleanupResult = cleanupMergeQuarantineEntity(
            sourceFolderPath: sourceFolderPath,
            mergeId: ctx.mergeId,
            workId: item.workId,
          );
        } catch (error) {
          if (error is PixivLibraryMergeSimulatedCrash) rethrow;
          await _markItemFailed(
            ctx,
            itemKey,
            reason: MergeReasonCode.cleanupPending.wire,
            message: '清理隔离实体异常（隔离路径保留，可续跑）：$error',
            stage: MergeItemStage.sourceCleanupIntended,
            retryable: true,
            errorText: error.toString(),
          );
          return;
        }
        if (cleanupResult.ok) {
          _hook('item:$itemKey:sourceCleanupDone');
          final quarantineRoot = p.dirname(quarantineEntity);
          var rootLeftover =
              FileSystemEntity.typeSync(quarantineRoot, followLinks: false) !=
                  FileSystemEntityType.notFound;
          if (rootLeftover) {
            try {
              if (FileSystemEntity.typeSync(quarantineRoot, followLinks: false) ==
                      FileSystemEntityType.directory &&
                  Directory(quarantineRoot).listSync(followLinks: false).isEmpty) {
                await Directory(quarantineRoot).delete();
              }
              rootLeftover =
                  FileSystemEntity.typeSync(quarantineRoot, followLinks: false) !=
                      FileSystemEntityType.notFound;
            } catch (_) {
              rootLeftover = true;
            }
          }
          if (rootLeftover) {
            await _markItemFailed(
              ctx,
              itemKey,
              reason: MergeReasonCode.cleanupPending.wire,
              message: '隔离实体已清理，但本 merge 自有空隔离目录仍残留（不切根，可续跑清理）：$quarantineRoot',
              stage: MergeItemStage.sourceCleanupIntended,
              retryable: true,
            );
            return;
          }
          final outerRoot = p.dirname(_quarantineContainerFor(ctx, item));
          var outerEmptyLeftover = false;
          try {
            if (FileSystemEntity.typeSync(outerRoot, followLinks: false) ==
                    FileSystemEntityType.directory &&
                Directory(outerRoot).listSync(followLinks: false).isEmpty) {
              await Directory(outerRoot).delete();
            }
            outerEmptyLeftover =
                FileSystemEntity.typeSync(outerRoot, followLinks: false) !=
                        FileSystemEntityType.notFound &&
                    FileSystemEntity.typeSync(outerRoot, followLinks: false) ==
                        FileSystemEntityType.directory &&
                    Directory(outerRoot).listSync(followLinks: false).isEmpty;
          } catch (_) {
            outerEmptyLeftover = false; // 非空/不可判定时只报告残留路径，不误判。
          }
          if (outerEmptyLeftover) {
            await _markItemFailed(
              ctx,
              itemKey,
              reason: MergeReasonCode.cleanupPending.wire,
              message: '隔离实体已清理，但本 merge 空隔离根目录仍残留（不切根，可续跑清理）：$outerRoot',
              stage: MergeItemStage.sourceCleanupIntended,
              retryable: true,
            );
            return;
          }
          await _unregisterOwnedItemPath(ctx, 'quarantines', item.itemKey);
          await _updateItem(
            ctx,
            itemKey,
            (i) => i.copyWith(
              state: MergeItemState.success,
              stage: MergeItemStage.sourceCleaned,
              reason: MergeReasonCode.moved.wire,
              reasonMessage: MergeReasonCode.moved.message,
              failedReason: null,
              retryable: false,
              error: null,
              handlingSteps: null,
              targetCoverStatus: MergeCoverStatus.registered,
              historyStatus: MergeHistoryMapStatus.mapped,
            ),
          );
          _hook('item:$itemKey:success');
          return;
        }
        await _markItemFailed(
          ctx,
          itemKey,
          reason: MergeReasonCode.cleanupPending.wire,
          message: '源隔离实体清理未完成（隔离路径保留，可续跑；绝不删隔离外对象）：'
              '${cleanupResult.error ?? cleanupResult.outcome.name}',
          stage: MergeItemStage.sourceCleanupIntended,
          retryable: true,
        );
        return;

      case MergeItemStage.sourceCleaned:
        // 已是 success 的终态（defensive）。
        return;

      case MergeItemStage.failed:
      case MergeItemStage.blocked:
        await _markItemFailed(
          ctx,
          itemKey,
          reason: MergeReasonCode.unknown.wire,
          message: 'journal 项停在未知/阻塞阶段，拒绝继续：$stage',
          stage: MergeItemStage.planned,
          retryable: true,
        );
        return;
    }
  }
}

Future<PixivEntityManifest> _loadManifestForItem(
    _MergeRunContext ctx, MergeItemPlan item) async {
  final cached = ctx.fullManifests[item.itemKey];
  if (cached != null) return cached;
  final stored = ctx.store.readManifest(ctx.mergeId, item.itemKey);
  if (stored != null) {
    if (stored.form != item.form ||
        stored.canonicalDigest != (item.manifestDigest ?? '')) {
      throw StateError('manifest 文件与计划摘要不一致');
    }
    return stored;
  }
  // 恢复：manifest 文件缺失时按源重算（只读）并核对摘要；不一致 → 失败。
  final rebuilt = await buildEntityManifest(item.sourcePath);
  if (rebuilt.form != item.form ||
      rebuilt.canonicalDigest != (item.manifestDigest ?? '')) {
    throw StateError('manifest 缺失且源已变化，不能重建');
  }
  await ctx.store.writeManifest(ctx.mergeId, item.itemKey, rebuilt);
  return rebuilt;
}

// ---------------------------------------------------------------------------
// 历史阶段 / 切根 / 收尾
// ---------------------------------------------------------------------------

MergeHistoryReport _historyWithBarrierReleased(
  MergeHistoryReport history,
  bool released,
) {
  return MergeHistoryReport(
    backups: history.backups,
    activeBackupByDbKey: history.activeBackupByDbKey,
    databaseStates: history.databaseStates,
    mappings: history.mappings,
    aliasMappings: history.aliasMappings,
    mappingCount: history.mappingCount,
    mainRowSelectionStats: history.mainRowSelectionStats,
    unmappedOldTargets: history.unmappedOldTargets,
    anomalies: history.anomalies,
    imageFavoritesAudit: history.imageFavoritesAudit,
    barrierReleased: released,
    extra: history.extra,
  );
}

Future<void> _runHistoryStage(_MergeRunContext ctx) async {
  await _refreshJournal(ctx);
  final barrier = HistoryWriteBarrier.instance;
  final mappings = <MergeHistoryMapping>[];
  final blocked = <String>{};
  for (final item in ctx.journal.items) {
    final mapped = item.state == MergeItemState.success ||
        item.state == MergeItemState.duplicate;
    if (mapped && item.oldTarget != null && item.newTarget != null) {
      mappings.add(MergeHistoryMapping(
        oldTarget: item.oldTarget!,
        newTarget: item.newTarget!,
        itemKey: item.itemKey,
        workId: item.workId,
        sourceFolderId: item.sourceFolderId,
        targetFolderId: item.targetFolderId,
        isDuplicate: item.state == MergeItemState.duplicate,
      ));
    }
    if ((item.state == MergeItemState.conflict ||
            item.state == MergeItemState.unprocessed) &&
        item.oldTarget != null &&
        isPixivLocalFolderHistoryTarget(item.oldTarget!)) {
      blocked.add(item.oldTarget!);
    }
  }
  final oldToNew = <String, String>{
    for (final mapping in mappings) mapping.oldTarget: mapping.newTarget,
  };
  try {
    if (barrier.isIdle) {
      barrier.arm(
        ctx.mergeId,
        oldToNewMappings: oldToNew,
        blockedOldTargets: blocked,
      );
      await _updateJournal(ctx, (j) => j.copyWith(
          guards: <String, Object?>{
            ...j.guards,
            'historyBarrierArmed': true,
          }));
      _hook('history:armed');
    } else if (barrier.writerMergeId != ctx.mergeId) {
      throw StateError(
          '历史写屏障由其它合并持有（${barrier.writerMergeId ?? barrier.state.name}），拒绝进入历史阶段');
    }
    if (barrier.isArmed) {
      await barrier.acquireMergeWriter();
    }
    if (!barrier.isWriterHeld || barrier.writerMergeId != ctx.mergeId) {
      throw StateError('未能取得本次合并的历史写 writer');
    }
  } catch (error) {
    if (error is PixivLibraryMergeSimulatedCrash) rethrow;
    await _updateJournal(
      ctx,
      (j) => j.copyWith(
        guards: <String, Object?>{
          ...j.guards,
          'historyBarrierArmed': barrier.isBusy ? true : j.historyBarrierArmed,
        },
        lastError: '历史屏障进入失败：$error',
      ),
    );
    throw _MergeAbort('historyBarrierFailed', '历史写屏障/writer 进入失败：$error');
  }
  await _updateJournal(
    ctx,
    (j) => j.copyWith(
      phase: MergePhase.history,
      guards: <String, Object?>{
        ...j.guards,
        'historyBarrierArmed': true,
      },
    ),
  );
  _hook('history:writerAcquired');
  _reportProgress(ctx, 'history');
  MergeHistoryApplyResult result;
  try {
    result = await applyPixivMergeHistory(
      store: ctx.store,
      mergeId: ctx.mergeId,
      mappings: mappings,
      blockedOldTargets: blocked,
      dataRoots: ctx.env.options.historyDataRoots,
      barrier: barrier,
      previousReport: ctx.journal.history,
      // ignore: invalid_use_of_visible_for_testing_member
      debugOnStage: (stage) {
        _hook('history.e:$stage');
      },
    );
  } catch (error) {
    if (error is PixivLibraryMergeSimulatedCrash) rethrow;
    final reloaded = ctx.store.readJournal();
    if (reloaded.isValid) ctx.journal = reloaded.journal!;
    ctx.errors.add('历史阶段异常：$error');
    throw _MergeAbort('historyFailed', '历史阶段异常（不切根，可显式恢复）：$error');
  }
  final reloaded = ctx.store.readJournal();
  if (reloaded.isValid) ctx.journal = reloaded.journal!;
  if (!result.success) {
    final message = result.error ?? result.failedStage ?? '未知错误';
    ctx.errors.add('历史阶段失败：$message');
    throw _MergeAbort('historyFailed', '历史阶段失败（不切根，可显式恢复）：$message');
  }
  await _setJournalExtra(ctx, 'historyCompleted', true);
  _hook('history:completed');
}

String _locationsDigest(String dataPath) {
  try {
    final file = File(p.join(dataPath, 'pixiv_library_locations.json'));
    if (!file.existsSync()) return '';
    return _sha256Hex(file.readAsBytesSync());
  } catch (_) {
    return '';
  }
}

Future<void> _applyCutoverSettings(
  _MergeRunContext ctx,
  String target,
) async {
  await _updateJournal(ctx, (j) {
    return j.copyWith(cutover: <String, Object?>{
      ...j.cutover,
      'locationsWritten': true,
      'locationsDigest': _locationsDigest(ctx.env.dataPath),
    });
  });
  _hook('cutover:locationsWritten');
  final apply = ctx.env.options.applySettings;
  if (apply != null) {
    await apply(target);
  } else {
    // locations 已有独立的恢复记录。此处不能抢先改 live，否则磁盘写入
    // 失败后仍会读到目标根，并可能被下一次无关设置保存带入磁盘。
    // forcePublishSlots：本进程里可能还留着上次「改下载目录但保存失败」的
    // pending 旧值；合并切根是显式的权威切换，成功后必须让 live 与磁盘一起
    // 指向 target 并丢弃旧 pending，否则下面的切根校验会读到旧值而失败，
    // 随后的同进程恢复也会卡在「磁盘已是 target、live 仍是旧值」。
    await appdata.settingsCommit.commitPatch(
      {pixivDownloadDirSettingIndex: target},
      reason: 'pixivLibraryMergeCutover',
      forcePublishSlots: const <int>{pixivDownloadDirSettingIndex},
    );
  }
  await _updateJournal(ctx, (j) => j.copyWith(cutover: <String, Object?>{
        ...j.cutover,
        'settingsWritten': true,
      }));
  _hook('cutover:settingsWritten');
}

Future<void> _runCutover(_MergeRunContext ctx) async {
  await _refreshJournal(ctx);
  final cutoverPreCheckFailures =
      await _verifySuccessBeforeCutover(ctx, phaseLabel: '切根前');
  if (cutoverPreCheckFailures.isNotEmpty) {
    throw _MergeAbort(
      'cutoverVerifyFailed',
      '切根前逐项重验失败（未写 locations/settings，保留 journal）：'
          '${cutoverPreCheckFailures.take(3).join('；')}',
    );
  }
  await _updateJournal(
    ctx,
    (j) => j.copyWith(
      phase: MergePhase.cutover,
      cutover: <String, Object?>{...j.cutover, 'intended': true},
    ),
  );
  _hook('cutover:intended');
  _reportProgress(ctx, 'cutover');
  final env = ctx.env;
  final bad = <String>[];
  for (final item in ctx.journal.items) {
    if (item.state == MergeItemState.move ||
        item.state == MergeItemState.failed ||
        item.state == MergeItemState.unprocessed) {
      bad.add('${item.itemKey}:${item.state.wire}');
    }
    if (item.state == MergeItemState.success &&
        item.targetCoverStatus != MergeCoverStatus.registered) {
      bad.add('${item.itemKey}:cover=${item.targetCoverStatus?.wire}');
    }
  }
  for (final folder in ctx.journal.folders) {
    if (folder.isNew && folder.state != MergeFolderState.created) {
      bad.add('folder:${folder.sourceFolderId}:${folder.state.wire}');
    }
  }
  if (bad.isNotEmpty) {
    throw _MergeAbort('cutoverVerifyFailed',
        '切根前存在未收敛项/未完成文件夹：${bad.take(5).join('、')}');
  }
  final residual = _collectOwnedResidualPaths(ctx);
  if (residual.isNotEmpty) {
    throw _MergeAbort('cutoverVerifyFailed',
        '切根前仍存在 merge 自有 staging/probe/quarantine 残留：${residual.take(3).join('、')}');
  }
  // 若 locations 尚未写，做完整的环境重检（T-M4/S2/相关任务/结构/待处理）。
  if (ctx.journal.cutover['locationsWritten'] != true) {
    _LocationsSnapshot locations;
    try {
      locations = _readLocationsSnapshot(env.dataPath);
    } on _LocationsCorrupt catch (error) {
      throw _MergeAbort('cutoverVerifyFailed', 'locations 快照不可读：${error.message}');
    }
    final sourceInspect = inspectPixivLibraryReadOnly(ctx.sourceRoot);
    final targetInspect = inspectPixivLibraryReadOnly(ctx.targetRoot);
    final blockers = await _collectRootBlockers(
      env: env,
      sourceRoot: ctx.sourceRoot,
      targetRoot: ctx.targetRoot,
      source: sourceInspect,
      target: targetInspect,
      locations: locations,
      ignoreOwnJournal: true,
      ignoredOwnedPrefixes: _ownedPrefixes(ctx.journal),
      checkCurrentRoot: true,
      checkRunningTask: false,
      requireSourcePixivRows: false,
    );
    if (blockers.isNotEmpty) {
      throw _MergeAbort(
        'cutoverVerifyFailed',
        '切根前环境重检未通过：${blockers.first.message}',
        detail: blockers
            .map((b) => '${b.code}: ${b.message}')
            .join('\n'),
      );
    }
  }
  PixivMergeRootCutoverResult result;
  try {
    result = await applyPixivMergeRootCutover(
      lease: ctx.lease,
      sourceRoot: ctx.sourceRoot,
      targetRoot: ctx.targetRoot,
      targetLibraryId: ctx.journal.targetLibraryId,
      applySettings: (target) => _applyCutoverSettings(ctx, target),
    );
  } catch (error) {
    if (error is PixivLibraryMergeSimulatedCrash) rethrow;
    final reloaded = ctx.store.readJournal();
    if (reloaded.isValid) ctx.journal = reloaded.journal!;
    throw _MergeAbort('cutoverFailed', '切根 locations/settings 提交失败（保留 journal，可显式恢复）：$error');
  }
  final after = _readLocationsSnapshot(env.dataPath);
  final configured = env.configuredPixivRoot;
  final raw = configured.isEmpty ? env.defaultPixivRoot : configured;
  final current = _resolveWithRedirects(after.redirects, raw);
  if (!p.equals(current, ctx.targetRoot)) {
    throw _MergeAbort('cutoverVerifyFailed',
        '切根后 settings[146]/生效根未指向目标（$current）；保留 journal，可恢复重试');
  }
  final sourceStillRoot = after.roots.any((root) =>
      p.equals(_norm(root), ctx.sourceRoot) ||
      p.equals(_resolveWithRedirects(after.redirects, root), ctx.sourceRoot));
  if (sourceStillRoot) {
    throw _MergeAbort('cutoverVerifyFailed', '切根后 roots 仍包含源根，拒绝标记 cutoverDone');
  }
  if (!after.residualRoots.any((root) => _sameLocation(root, ctx.sourceRoot))) {
    throw _MergeAbort('cutoverVerifyFailed', '切根后 residualRoots 未包含源根，拒绝标记 cutoverDone');
  }
  await _updateJournal(ctx, (j) {
    return j.copyWith(cutover: <String, Object?>{
      ...j.cutover,
      'intended': true,
      'locationsWritten': true,
      'settingsWritten': true,
      'done': true,
      'locationsDigest': _locationsDigest(env.dataPath),
      'result': result.toJson(),
      'doneAt': _nowMs(),
    });
  });
  _hook('cutover:done');
}

Future<bool> _completeAliasAndBarrier(_MergeRunContext ctx) async {
  await _refreshJournal(ctx);
  final barrier = HistoryWriteBarrier.instance;
  final journal = ctx.journal;
  if (barrier.isIdle) {
    // 新进程（旧页面不存在）：按计划不重建 alias；历史已完成，没有活动 writer。
    await _updateJournal(
      ctx,
      (j) => j.copyWith(
          history: _historyWithBarrierReleased(j.history, true)),
    );
    return true;
  }
  if (barrier.writerMergeId != ctx.mergeId) {
    ctx.errors.add(
        '切根后历史写屏障不属于本次合并（state=${barrier.state.name}, writer=${barrier.writerMergeId}），不释放、不删 journal');
    return false;
  }
  if (barrier.isArmed) {
    await barrier.acquireMergeWriter();
  }
  if (!barrier.isWriterHeld) {
    ctx.errors.add('切根后历史写屏障状态为 ${barrier.state.name}，无法安全登记 alias/释放');
    return false;
  }
  final aliases = <String, String>{
    for (final mapping in journal.history.aliasMappings)
      mapping.oldTarget: mapping.newTarget,
  };
  // 以 journal items 的最终映射补全（E 的报告理应镜像同一表）；缺项由 barrier
  // release 的 expectedMappings 核对拦下。
  for (final item in journal.items) {
    final mapped = item.state == MergeItemState.success ||
        item.state == MergeItemState.duplicate;
    if (mapped && item.oldTarget != null && item.newTarget != null) {
      aliases.putIfAbsent(item.oldTarget!, () => item.newTarget!);
    }
  }
  try {
    HistoryTargetAliasRegistry.instance.registerAll(aliases);
    _hook('cutover:aliasRegistered');
    await barrier.releaseAfterCutoverAndDrain();
    _hook('cutover:barrierReleased');
  } catch (error) {
    if (error is PixivLibraryMergeSimulatedCrash) rethrow;
    ctx.errors.add('切根后 alias 登记/释放历史写屏障失败（不删 journal、不释放 writer）：$error');
    return false;
  }
  await _updateJournal(
    ctx,
    (j) => j.copyWith(history: _historyWithBarrierReleased(j.history, true)),
  );
  return true;
}

List<String> _collectOwnedResidualPaths(_MergeRunContext ctx) {
  final out = <String>{};
  void addIfExists(Object? rawPath) {
    final path = rawPath?.toString().trim() ?? '';
    if (path.isEmpty) return;
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        out.add(_norm(path));
      }
    } catch (_) {}
  }

  for (final record in _ownedRecords(ctx.journal, 'probes')) {
    addIfExists(record['path']);
  }
  for (final record in _ownedRecords(ctx.journal, 'stagingItems')) {
    addIfExists(record['path']);
  }
  final stagingRoots = ctx.journal.ownedPaths['stagingRoots'];
  if (stagingRoots is List) {
    for (final root in stagingRoots) {
      addIfExists(root);
    }
  }
  for (final record in _ownedRecords(ctx.journal, 'quarantines')) {
    addIfExists(record['path']);
    addIfExists(record['container']);
  }
  return out.toList()..sort();
}

String _currentRootOr(_MergeRunContext ctx) {
  try {
    final locations = _readLocationsSnapshot(ctx.env.dataPath);
    final configured = ctx.env.configuredPixivRoot;
    final raw = configured.isEmpty ? ctx.env.defaultPixivRoot : configured;
    return _resolveWithRedirects(locations.redirects, raw);
  } catch (_) {
    return ctx.journal.cutover['done'] == true ? ctx.targetRoot : ctx.sourceRoot;
  }
}

List<String> _managedExcludedFrom(MergeJournal journal) {
  final raw = journal.extra['managedFilesExcluded'];
  if (raw is List) {
    return <String>[
      for (final entry in raw)
        if (entry is String) entry,
    ];
  }
  return const <String>[];
}

List<String> _errorsFromJournalExtra(MergeJournal journal) {
  final raw = journal.extra['errors'];
  if (raw is List) {
    return <String>[
      for (final entry in raw)
        if (entry is String) entry,
    ];
  }
  return <String>[];
}

MergeReport _buildReport(
  _MergeRunContext ctx, {
  required MergePhase phase,
  required bool partial,
  String? error,
  List<MergeBlocker> blockers = const <MergeBlocker>[],
}) {
  final journal = ctx.journal;
  final retained = <MergeRetainedItem>[];
  final rawBase = journal.extra['retainedBase'];
  if (rawBase is List) {
    for (final raw in rawBase) {
      if (raw is! Map) continue;
      try {
        retained.add(MergeRetainedItem.fromJson(_stringKeyed(raw)));
      } catch (_) {
        // 报告保留项草案若有坏条目，不阻断报告生成。
      }
    }
  }
  for (final item in journal.items) {
    final entry = _retainedForItem(
      item,
      sourceRoot: ctx.sourceRoot,
      targetRoot: ctx.targetRoot,
    );
    if (entry != null) retained.add(entry);
  }
  final retainedCounts = MergeRetainedCounts.fromItems(retained);
  int count(MergeItemState state) =>
      journal.items.where((item) => item.state == state).length;
  final summary = MergeSummary(
    movedCount: count(MergeItemState.success),
    duplicateCount: count(MergeItemState.duplicate),
    conflictCount: count(MergeItemState.conflict),
    failedCount: count(MergeItemState.failed),
    unprocessedCount: count(MergeItemState.unprocessed),
    totalCount: journal.items.length,
    moveBytes: ctx.totalMoveBytes,
    safetyMargin: pixivMergeSafetyMarginBytes(ctx.totalMoveBytes),
    estimatedRequired:
        pixivMergeEstimatedRequiredBytes(ctx.totalMoveBytes),
    copiedBytes: ctx.copiedBytes,
    elapsedMs: ctx.elapsedMs,
  );
  final errors = <String>[..._errorsFromJournalExtra(journal)];
  for (final entry in ctx.errors) {
    if (!errors.contains(entry)) errors.add(entry);
  }
  if (error != null && !errors.contains(error)) errors.add(error);
  return MergeReport(
    mergeId: ctx.mergeId,
    generatedAt: journal.createdAt ?? _nowMs(),
    updatedAt: _nowMs(),
    partial: partial,
    phase: phase,
    sourceRoot: ctx.sourceRoot,
    targetRoot: ctx.targetRoot,
    currentRoot: _currentRootOr(ctx),
    appVersion: ctx.appVersion,
    stopRequested: journal.stopRequested,
    targetWritesStarted: journal.targetWritesStarted,
    summary: summary,
    items: journal.items,
    retainedItems: retained,
    retainedCounts: retainedCounts,
    folders: journal.folders,
    history: journal.history,
    blockers: blockers,
    errors: errors,
    ownedResidualPaths: _collectOwnedResidualPaths(ctx),
    managedFilesExcluded: _managedExcludedFrom(journal),
    lastError: error ?? journal.lastError,
  );
}

Future<void> _safeSetJournalFailure(
  _MergeRunContext ctx,
  String message,
) async {
  try {
    final updated = await _serialJournalMutation(() async {
      final loaded = ctx.store.readJournal();
      if (!loaded.isValid) return null;
      return ctx.store.updateJournal((j) => j.copyWith(
            phase: MergePhase.failed,
            partial: true,
            lastError: message,
          ));
    });
    if (updated == null) return;
    ctx.journal = updated;
  } catch (_) {
    // 收尾失败尽力而为；原 journal 保留（或已损坏），不掩盖原始错误。
  }
}

Future<PixivLibraryMergeResult> _finalizePartial(
  _MergeRunContext ctx, {
  required MergePhase phase,
  required bool stopped,
  String? error,
  List<MergeBlocker> blockers = const <MergeBlocker>[],
}) async {
  try {
    await _updateJournal(
      ctx,
      (j) {
        final merged = _errorsFromJournalExtra(j);
        for (final entry in <String?>[...ctx.errors, error]) {
          if (entry != null && !merged.contains(entry)) merged.add(entry);
        }
        return j.copyWith(
          phase: phase,
          partial: true,
          lastError: error ?? j.lastError,
          reportPath: ctx.store.reportPathFor(ctx.mergeId),
          extra: <String, Object?>{...j.extra, 'errors': merged},
        );
      },
    );
  } catch (writeError) {
    ctx.errors.add('收尾写 journal 失败：$writeError');
  }
  MergeReport? report;
  try {
    report = _buildReport(
      ctx,
      phase: phase,
      partial: true,
      error: error,
      blockers: blockers,
    );
    await ctx.store.writeReport(report);
    _hook('report:written:partial');
  } catch (writeError) {
    if (writeError is PixivLibraryMergeSimulatedCrash) rethrow;
    ctx.errors.add('写部分报告失败：$writeError');
  }
  final failures = <String>[
    ...ctx.errors,
    if (error != null && !ctx.errors.contains(error)) error,
  ];
  _log(
    'partial/stopped mergeId=${ctx.mergeId} phase=${phase.wire} '
    'error=${error ?? ''}',
    level: LogLevel.warning,
  );
  try {
    ctx.handle.finish(
      completed: false,
      failures: failures.isEmpty ? null : failures,
      detail: stopped
          ? '已停止：已完成项保留，未处理项仍在源；不会自动回滚，也不会自动继续'
          : '部分完成，可显式继续合并',
    );
  } catch (_) {}
  return PixivLibraryMergeResult(
    mergeId: ctx.mergeId,
    partial: true,
    stopped: stopped,
    report: report,
    error: error,
  );
}

Future<PixivLibraryMergeResult> _finalizeSuccess(_MergeRunContext ctx) async {
  _reportProgress(ctx, 'reporting');
  MergeReport? report;
  try {
    await _updateJournal(
      ctx,
      (j) => j.copyWith(
        phase: MergePhase.reporting,
        partial: false,
        lastError: null,
        reportPath: ctx.store.reportPathFor(ctx.mergeId),
      ),
    );
    report = _buildReport(ctx, phase: MergePhase.completed, partial: false);
    await ctx.store.writeReport(report);
    _hook('report:written:final');
    await ctx.store.archiveJournal(expectedMergeId: ctx.mergeId);
    _hook('journal:archived');
    await ctx.store.clearJournal(mergeId: ctx.mergeId);
    _hook('journal:cleared');
    _log('completed mergeId=${ctx.mergeId} target=${ctx.targetRoot}');
    ctx.handle.finish(
      completed: true,
      detail: 'Pixiv 库合并完成，当前 Pixiv 下载根已切换到目标库',
    );
    return PixivLibraryMergeResult(
      mergeId: ctx.mergeId,
      success: true,
      report: report,
    );
  } on PixivLibraryMergeSimulatedCrash {
    rethrow;
  } catch (error) {
    ctx.errors.add('最终收尾失败（保留 journal，可显式恢复）：$error');
    return _finalizePartial(
      ctx,
      phase: MergePhase.failed,
      stopped: false,
      error: '最终收尾失败（保留 journal，可显式恢复）：$error',
    );
  }
}

Future<PixivLibraryMergeResult> _finishAfterCutover(
    _MergeRunContext ctx) async {
  _reportProgress(ctx, 'reporting');
  final barrierOk = await _completeAliasAndBarrier(ctx);
  if (!barrierOk) {
    final message = ctx.errors.isEmpty
        ? '切根后 alias/历史写屏障收尾失败（保留 journal）'
        : ctx.errors.last;
    return _finalizePartial(
      ctx,
      phase: MergePhase.failed,
      stopped: false,
      error: message,
    );
  }
  return _finalizeSuccess(ctx);
}

Future<PixivLibraryMergeResult> _runInsideWriter(
    _MergeRunContext ctx) async {
  try {
    ctx.appVersion =
        ctx.journal.extra['appVersion']?.toString() ?? ctx.appVersion;
    if (ctx.journal.cutover['done'] == true) {
      return await _finishAfterCutover(ctx);
    }
    if (ctx.isResume) {
      await _prepareResumeItems(ctx);
    }
    if (!ctx.journal.targetWritesStarted) {
      await _updateJournal(
        ctx,
        (j) => j.copyWith(
          targetWritesStarted: true,
          phase: MergePhase.probing,
        ),
      );
      _hook('journal:targetWritesStarted');
    }
    _reportProgress(ctx, 'preparing');
    await _ensureManifests(ctx);
    var journal = await _refreshJournal(ctx);
    if (journal.extra['itemsCompleted'] != true) {
      if (journal.extra['probeDone'] != true) {
        await _runProbes(ctx);
      } else {
        final cleanupError = await _cleanupRecordedProbes(ctx);
        if (cleanupError != null) {
          throw _MergeAbort(
              'probeFailed', '清理上次遗留的自有写探针失败：$cleanupError');
        }
      }
      await _ensureFolders(ctx);
      await _processItems(ctx);
      await _refreshJournal(ctx);
      _computeProgressBase(ctx);
      final items = ctx.journal.items;
      final unresolved = items
          .where((i) =>
              i.state == MergeItemState.move ||
              i.state == MergeItemState.unprocessed ||
              i.state == MergeItemState.failed)
          .toList();
      final folderFailed = ctx.journal.folders
          .any((f) => f.isNew && f.state == MergeFolderState.failed);
      final hasStop = ctx.journal.stopRequested &&
          items.any((i) => i.state == MergeItemState.unprocessed);
      if (hasStop) {
        await _updateJournal(
          ctx,
          (j) => j.copyWith(phase: MergePhase.stopped, partial: true),
        );
        return await _finalizePartial(
          ctx,
          phase: MergePhase.stopped,
          stopped: true,
          error: null,
        );
      }
      if (unresolved.isNotEmpty || folderFailed) {
        final messages = <String>[];
        if (folderFailed) {
          messages.add('存在目标文件夹创建失败（本次不切根，修复后可显式恢复）');
        }
        final firstFailed =
            items.where((i) => i.state == MergeItemState.failed).firstOrNull;
        if (firstFailed != null) {
          messages.add(
              '首项失败：${firstFailed.itemKey}（${firstFailed.failedReason ?? firstFailed.reason}）'
              '${firstFailed.isPublishIncomplete ? '；需人工保留/移走 final 半成品后恢复' : ''}');
        }
        final remaining =
            items.where((i) => i.state == MergeItemState.move).length;
        if (remaining > 0) messages.add('仍有 $remaining 项未开始/未完成');
        if (items.any((i) => i.state == MergeItemState.unprocessed)) {
          messages.add('存在未处理项');
        }
        final message = messages.isEmpty ? '存在未收敛的项，不能切根' : messages.join('；');
        await _safeSetJournalFailure(ctx, message);
        return await _finalizePartial(
          ctx,
          phase: MergePhase.failed,
          stopped: false,
          error: message,
        );
      }
      final residual = _collectOwnedResidualPaths(ctx);
      if (residual.isNotEmpty) {
        final message =
            '存在 merge 自有 staging/probe/quarantine 残留，禁止切根：${residual.take(3).join('、')}';
        await _safeSetJournalFailure(ctx, message);
        return await _finalizePartial(
          ctx,
          phase: MergePhase.failed,
          stopped: false,
          error: message,
        );
      }
      await _setJournalExtra(ctx, 'itemsCompleted', true);
      journal = ctx.journal;
      // 条目全部收敛后、进入 history 前再检查一次停止请求：若在最后一项完成
      // 到这里之间到达，必须在安全边界停住，不执行 history/cutover。
      final stopBeforeHistory = await _serialJournalMutation(() async {
        final loaded = ctx.store.readJournal();
        if (loaded.isValid) ctx.journal = loaded.journal!;
        return ctx.journal.stopRequested;
      });
      if (stopBeforeHistory) {
        await _updateJournal(
          ctx,
          (j) => j.copyWith(phase: MergePhase.stopped, partial: true),
        );
        return await _finalizePartial(
          ctx,
          phase: MergePhase.stopped,
          stopped: true,
          error: null,
        );
      }
      journal = ctx.journal;
    }
    await _refreshJournal(ctx);
    final preHistoryFailures = await _verifySuccessBeforeCutover(
      ctx,
      phaseLabel: 'history 前',
    );
    if (preHistoryFailures.isNotEmpty) {
      final message = '切根前逐项重验失败，未进入 history/cutover：'
          '${preHistoryFailures.take(3).join('；')}';
      await _safeSetJournalFailure(ctx, message);
      return await _finalizePartial(
        ctx,
        phase: MergePhase.failed,
        stopped: false,
        error: message,
      );
    }
    journal = ctx.journal;
    if (journal.extra['historyCompleted'] != true) {
      await _setPhase(ctx, MergePhase.history);
      await _runHistoryStage(ctx);
      journal = ctx.journal;
    }
    await _runCutover(ctx);
    return await _finishAfterCutover(ctx);
  } on _MergeAbort catch (error) {
    ctx.errors.add(error.message);
    await _safeSetJournalFailure(ctx, error.message);
    final blockers = error.detail == null
        ? const <MergeBlocker>[]
        : <MergeBlocker>[
            _blocker(error.code, error.message, detail: error.detail),
          ];
    return await _finalizePartial(
      ctx,
      phase: MergePhase.failed,
      stopped: false,
      error: error.message,
      blockers: blockers,
    );
  } on PixivLibraryMergeSimulatedCrash {
    rethrow;
  } catch (error) {
    ctx.errors.add('未预期异常：$error');
    await _safeSetJournalFailure(ctx, '未预期异常：$error');
    return await _finalizePartial(
      ctx,
      phase: MergePhase.failed,
      stopped: false,
      error: '未预期异常：$error',
    );
  }
}

// ---------------------------------------------------------------------------
// 服务内存态 / 公开 start·resume·stop·abandon 等
// ---------------------------------------------------------------------------

/// 所有本服务的 journal 读改写（含 requestStop 并发写）串行化，避免
/// stopRequested 与执行器阶段更新互相覆盖（B 的 updateJournal 是读-改-写）。
Future<void> _journalWriteTail = Future<void>.value();

Future<T> _serialJournalMutation<T>(Future<T> Function() action) async {
  final previous = _journalWriteTail;
  final done = Completer<void>();
  _journalWriteTail = done.future;
  await previous;
  try {
    return await action();
  } finally {
    if (!done.isCompleted) done.complete();
  }
}

Future<PixivLibraryMergeResult>? _activeFuture;
bool _starting = false;
String? _activeMergeId;
_MergeEnv? _activeEnv;

/// 当前本进程是否有合并正在执行（含正在获取 gate/预检的启动窗口）。
bool get isPixivLibraryMergeRunning => _activeFuture != null || _starting;

/// 当前正在执行的 mergeId（未运行为 null）。
String? get currentPixivLibraryMergeId => _activeMergeId;

Future<String> _resolveAppVersion(PixivLibraryMergeOptions options) async {
  final override = options.appVersion;
  if (override != null && override.trim().isNotEmpty) return override.trim();
  try {
    final info = await PackageInfo.fromPlatform();
    final version = info.version.trim();
    final build = info.buildNumber.trim();
    if (version.isEmpty) return 'unknown';
    return build.isEmpty ? version : '$version+$build';
  } catch (_) {
    return 'unknown';
  }
}

String _newMergeId() =>
    'merge-${DateTime.now().millisecondsSinceEpoch}-${_uuid().substring(0, 8)}';

/// 注册 C 的 checkpoint 实际恢复处理器（只在该 handler 被调用时显式恢复；
/// 绝不自动 resume）。幂等；F/启动应在用户可触发恢复前调用本函数。
void ensurePixivLibraryMergeResumeHandlerRegistered() {
  if (PixivLibraryMergeGate.registeredResumeHandler == null) {
    PixivLibraryMergeGate.registerResumeHandler(() => resumePixivLibraryMerge());
  }
}

MergeJournal _initialJournal({
  required String mergeId,
  required _PreflightDraft draft,
  required String appVersion,
  required String dataPath,
}) {
  final plan = draft.plan;
  final now = _nowMs();
  final moveOrder = <String>[
    for (final item in plan.items)
      if (item.state == MergeItemState.move) item.itemKey,
  ];
  final retainedBase = <Object?>[
    for (final entry in plan.retainedItems)
      if (entry.kind == MergeRetainedKind.nonPixivRow ||
          entry.kind == MergeRetainedKind.unknownEntry)
        entry.toJson(),
  ];
  final blocked = <String>[
    for (final item in plan.items)
      if ((item.state == MergeItemState.conflict ||
              item.state == MergeItemState.unprocessed) &&
          item.oldTarget != null &&
          isPixivLocalFolderHistoryTarget(item.oldTarget!))
        item.oldTarget!,
  ];
  final locations = _readLocationsSnapshot(dataPath);
  return MergeJournal(
    mergeId: mergeId,
    createdAt: now,
    updatedAt: now,
    phase: MergePhase.prepared,
    sourceRoot: plan.sourceRoot,
    targetRoot: plan.targetRoot,
    sourceLibraryId: plan.sourceLibraryId,
    targetLibraryId: plan.targetLibraryId,
    planFingerprint: plan.fingerprint,
    targetWritesStarted: false,
    folders: plan.folders,
    items: plan.items,
    history: MergeHistoryReport(
      mappings: plan.historyMappings,
      mappingCount: plan.historyMappings.length,
      aliasMappings: const <MergeHistoryMapping>[],
      barrierReleased: false,
    ),
    locations: locations.toJson(),
    ownedPaths: <String, Object?>{
      'probes': <Object?>[],
      'stagingItems': <Object?>[],
      'stagingRoots': <Object?>[],
      'quarantines': <Object?>[],
      'folderAttempts': <Object?>[],
      'createdFolders': <Object?>[],
    },
    extra: <String, Object?>{
      'moveOrder': moveOrder,
      'retainedBase': retainedBase,
      'blockedOldTargets': blocked,
      'appVersion': appVersion,
      'space': draft.space?.toJson(),
      'managedFilesExcluded': <Object?>[],
    },
    reportPath: null,
    partial: false,
  );
}

Future<PixivLibraryMergeResult> _executeRun({
  required _MergeEnv env,
  required PixivLibraryMergeLease lease,
  required MigrationTaskHandle handle,
  required MergeJournal journal,
  required Map<String, PixivEntityManifest> fullManifests,
  required bool isResume,
}) async {
  final ctx = _MergeRunContext(
    env: env,
    lease: lease,
    journal: journal,
    handle: handle,
    fullManifests: fullManifests,
    isResume: isResume,
  );
  ctx.appVersion = journal.extra['appVersion']?.toString() ??
      await _resolveAppVersion(env.options);
  _computeProgressBase(ctx);
  _activeMergeId = journal.mergeId;
  _activeEnv = env;
  try {
    return await PixivLibraryMergeBarrier.instance
        .runExclusive(lease, () => _runInsideWriter(ctx));
  } on PixivLibraryMergeSimulatedCrash catch (error) {
    try {
      handle.fail(error);
    } catch (_) {}
    rethrow;
  } catch (error) {
    ctx.errors.add('执行异常：$error');
    await _safeSetJournalFailure(ctx, '执行异常：$error');
    return await _finalizePartial(
      ctx,
      phase: MergePhase.failed,
      stopped: false,
      error: '执行异常：$error',
    );
  } finally {
    try {
      await lease.release();
    } catch (_) {}
    _activeFuture = null;
    _activeMergeId = null;
    _activeEnv = null;
  }
}

/// 根锁（固定 source → target）：merge-owner 能力调用 `PixivLibrary.exclusive`，
/// 与可能已在飞的普通根 exclusive 互斥；不触发维护。必须只在 gate hold 下调用。
Future<T> _withMergeRootLocks<T>(
  PixivLibraryMergeLease lease,
  String sourceRoot,
  String targetRoot,
  Future<T> Function() body,
) {
  final sourceCapability = lease.ownerCapabilityFor(sourceRoot);
  final targetCapability = lease.ownerCapabilityFor(targetRoot);
  return PixivLibrary(sourceRoot).exclusiveAsMergeOwner(
    sourceCapability,
    () => PixivLibrary(targetRoot).exclusiveAsMergeOwner(
      targetCapability,
      body,
    ),
  );
}

/// 确认后启动合并（§5.5/§11.4）。先只读预检与（可能的）指纹校验；获取 gate
/// lease（hold）后锁内重检并写 journal，随后由 `MigrationTaskController`
/// 持有任务、本服务持有后台 Future（页面只监听 progress/current）。
///
/// 返回 Future 在整个合并（成功/部分/停止）结束后完成，结果为
/// [PixivLibraryMergeResult]；预检 blockers/指纹不一致等前置拒绝以异常抛出，
/// 不写 journal/不开始任务。部分完成/失败通过结果对象的 `success==false` 与
/// 持久报告/任务壳 `finish(completed:false)` 表达，不抛未处理异常。
Future<PixivLibraryMergeResult> startPixivLibraryMerge({
  required String from,
  required String to,
  String? expectedFingerprint,
  PixivLibraryMergeOptions? options,
}) async {
  ensurePixivLibraryMergeResumeHandlerRegistered();
  if (_activeFuture != null || _starting) {
    throw StateError('已有 Pixiv 库合并正在运行，请等待完成或恢复当前任务');
  }
  _starting = true;
  final env = _MergeEnv(options ?? const PixivLibraryMergeOptions());
  try {
    final initial = await _buildPreflight(
      env: env,
      from: from,
      to: to,
      checkRunningTask: true,
    );
    if (initial.plan.blockers.isNotEmpty) {
      throw PixivLibraryMergePreflightException(initial.plan.blockers);
    }
    if (expectedFingerprint != null &&
        expectedFingerprint != initial.plan.fingerprint) {
      throw StateError('库状态已变化（预检指纹不一致），请重新预检');
    }
    final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
      from: initial.plan.sourceRoot,
      to: initial.plan.targetRoot,
      resuming: false,
    );
    MigrationTaskHandle? handle;
    try {
      return await _withMergeRootLocks(
          lease, initial.plan.sourceRoot, initial.plan.targetRoot, () async {
      // 锁内权威重检：指纹必须与用户确认展示的预检一致，否则不写盘。
      final confirmed = await _buildPreflight(
        env: env,
        from: from,
        to: to,
        checkRunningTask: false,
      );
      if (confirmed.plan.blockers.isNotEmpty ||
          confirmed.plan.fingerprint != initial.plan.fingerprint ||
          (expectedFingerprint != null &&
              confirmed.plan.fingerprint != expectedFingerprint)) {
        throw StateError('库状态已变化，请重新预检（未写入任何 journal/目标）');
      }
      final mergeId = _newMergeId();
      final appVersion = await _resolveAppVersion(options ?? const PixivLibraryMergeOptions());
      final journal = _initialJournal(
        mergeId: mergeId,
        draft: confirmed,
        appVersion: appVersion,
        dataPath: env.dataPath,
      );
      await env.store.writeJournal(journal);
      _hook('journal:prepared');
      final moveOrder = _moveOrderOf(journal);
      _log('start mergeId=$mergeId source=${journal.sourceRoot} '
          'target=${journal.targetRoot} moves=${moveOrder.length}');
      handle = MigrationTaskController.instance.begin(
        kind: kPixivLibraryMergeTaskKind,
        source: journal.sourceRoot,
        target: journal.targetRoot,
        total: moveOrder.length,
        unit: MigrationUnit.items,
      );
      final taskHandle = handle!;
      final future = _executeRun(
        env: env,
        lease: lease,
        handle: taskHandle,
        journal: journal,
        fullManifests: confirmed.manifests,
        isResume: false,
      );
      _activeFuture = future;
      return await future;
      });
    } catch (error) {
      final failedHandle = handle;
      if (failedHandle != null) {
        try {
          failedHandle.fail(error);
        } catch (_) {}
      }
      try {
        await lease.release();
      } catch (_) {}
      rethrow;
    }
  } finally {
    _starting = false;
  }
}

/// 显式恢复（只由用户点「继续合并」或 checkpoint.resume 调用；绝不自动）。
/// journal 不存在 → noop 结果；损坏/版本不支持 → 抛错且不删除任何文件。
Future<PixivLibraryMergeResult> resumePixivLibraryMerge({
  PixivLibraryMergeOptions? options,
}) async {
  ensurePixivLibraryMergeResumeHandlerRegistered();
  if (_activeFuture != null || _starting) {
    throw StateError('已有 Pixiv 库合并正在运行，不能并发恢复');
  }
  _starting = true;
  final env = _MergeEnv(options ?? const PixivLibraryMergeOptions());
  try {
    final loaded = env.store.readJournal();
    if (loaded.state == MergeJournalReadState.missing) {
      return PixivLibraryMergeResult.noopResult();
    }
    if (!loaded.isValid) {
      throw StateError(
          '合并 journal 损坏/版本不支持，不能恢复（保留 ${loaded.path} 供诊断，不删除）：${loaded.error ?? ''}');
    }
    final journal = loaded.journal!;
    final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
      from: journal.sourceRoot,
      to: journal.targetRoot,
      resuming: true,
    );
    MigrationTaskHandle? handle;
    try {
      return await _withMergeRootLocks(
          lease, journal.sourceRoot, journal.targetRoot, () async {
      if (journal.cutover['done'] != true) {
        final locations = _readLocationsSnapshot(env.dataPath);
        final sourceInspect = inspectPixivLibraryReadOnly(journal.sourceRoot);
        final targetInspect = inspectPixivLibraryReadOnly(journal.targetRoot);
        final blockers = await _collectRootBlockers(
          env: env,
          sourceRoot: journal.sourceRoot,
          targetRoot: journal.targetRoot,
          source: sourceInspect,
          target: targetInspect,
          locations: locations,
          ignoreOwnJournal: true,
          ignoredOwnedPrefixes: _ownedPrefixes(journal),
          checkCurrentRoot: journal.cutover['intended'] != true,
          checkRunningTask: false,
          requireSourcePixivRows: false,
        );
        if (blockers.isNotEmpty) {
          // 环境变化：写部分报告并停止，不破坏现场。
          final moveOrder = _moveOrderOf(journal);
          handle = MigrationTaskController.instance.begin(
            kind: kPixivLibraryMergeTaskKind,
            source: journal.sourceRoot,
            target: journal.targetRoot,
            total: moveOrder.length,
            unit: MigrationUnit.items,
          );
          final blockedHandle = handle!;
          final ctx = _MergeRunContext(
            env: env,
            lease: lease,
            journal: journal,
            handle: blockedHandle,
            isResume: true,
          );
          ctx.appVersion =
              journal.extra['appVersion']?.toString() ?? ctx.appVersion;
          _computeProgressBase(ctx);
          final message = '恢复前环境重检未通过：${blockers.first.message}';
          ctx.errors.add(message);
          await _safeSetJournalFailure(ctx, message);
          final result = await _finalizePartial(
            ctx,
            phase: MergePhase.failed,
            stopped: false,
            error: message,
            blockers: blockers,
          );
          try {
            await lease.release();
          } catch (_) {}
          return result;
        }
      }
      final moveOrder = _moveOrderOf(journal);
      handle = MigrationTaskController.instance.begin(
        kind: kPixivLibraryMergeTaskKind,
        source: journal.sourceRoot,
        target: journal.targetRoot,
        total: moveOrder.length,
        unit: MigrationUnit.items,
      );
      final taskHandle = handle!;
      final future = _executeRun(
        env: env,
        lease: lease,
        handle: taskHandle,
        journal: journal,
        fullManifests: const <String, PixivEntityManifest>{},
        isResume: true,
      );
      _activeFuture = future;
      return await future;
      });
    } catch (error) {
      final failedHandle = handle;
      if (failedHandle != null) {
        try {
          failedHandle.fail(error);
        } catch (_) {}
      }
      try {
        await lease.release();
      } catch (_) {}
      rethrow;
    }
  } finally {
    _starting = false;
  }
}

/// 显式停止请求：持久化 stopRequested=true 后返回；只在当前作品完成后生效，
/// 不中止正在进行的项、不回滚、不自动续跑。进入 history/cutover 后不再接受
/// 停止（返回 false）。参数 mergeId 可选：给了就只对同一 merge 生效。
Future<bool> requestPixivLibraryMergeStop([String? mergeId]) async {
  final env = _activeEnv ?? _MergeEnv(const PixivLibraryMergeOptions());
  // 读状态→判定→写 stopRequested 全在同一串行临界段内，避免与执行器的
  // phase/itemsCompleted 更新竞态（例如 stop 已返回 true 但 history 已开始）。
  return _serialJournalMutation(() async {
    final loaded = env.store.readJournal();
    if (!loaded.isValid) {
      if (loaded.state == MergeJournalReadState.missing) return false;
      throw StateError(
          '合并 journal 损坏/不可读，不能写停止请求（保留诊断）：${loaded.error ?? ''}');
    }
    final journal = loaded.journal!;
    if (mergeId != null && mergeId.isNotEmpty && journal.mergeId != mergeId) {
      return false;
    }
    if (journal.phase == MergePhase.history ||
        journal.phase == MergePhase.cutover ||
        journal.phase == MergePhase.reporting ||
        journal.phase == MergePhase.completed ||
        journal.extra['itemsCompleted'] == true) {
      return false; // 已进入收尾，不能中途停止；
    }
    if (journal.phase == MergePhase.stopped) return journal.stopRequested;
    if (journal.phase == MergePhase.failed) return false;
    if (journal.stopRequested) return true;
    await env.store.updateJournal((j) => j.copyWith(stopRequested: true));
    return true;
  });
}

/// 安全放弃：仅在 `targetWritesStarted==false` 且没有任何 probe/staging/
/// 目标文件夹/目标内容/源变更时允许（创建 probe/staging 前）。只删除
/// `App.dataPath` 下的自有 journal 及其 `.part`，并清内存 gate；不承诺清理
/// staging（窗口内不存在），绝不删源/目标已有内容，不写成功报告。
Future<bool> abandonPixivLibraryMergeBeforeTargetWrite({
  PixivLibraryMergeOptions? options,
}) async {
  if (_activeFuture != null || _starting) {
    throw StateError('合并正在运行，不能放弃；请先显式停止并等待当前作品完成');
  }
  final env = _MergeEnv(options ?? const PixivLibraryMergeOptions());
  final loaded = env.store.readJournal();
  if (loaded.state == MergeJournalReadState.missing) return false;
  if (!loaded.isValid) {
    throw StateError('合并 journal 损坏/版本不支持，不能放弃（保留诊断，不删除）');
  }
  final journal = loaded.journal!;
  if (journal.targetWritesStarted) {
    throw StateError('targetWritesStarted=true：已越出放弃窗口（创建 probe/staging 之前才允许），只能显式停止或恢复，不自动回滚');
  }
  for (final key in <String>[
    'probes',
    'stagingItems',
    'stagingRoots',
    'quarantines',
    'folderAttempts',
    'createdFolders',
  ]) {
    final raw = journal.ownedPaths[key];
    if (raw is List && raw.isNotEmpty) {
      throw StateError('journal 已登记目标侧/自有写入证据（$key），放弃窗口已关闭，拒绝放弃');
    }
  }
  for (final root in <String>[journal.sourceRoot, journal.targetRoot]) {
    final probe = p.join(root, '.pixiv_merge_probe_${journal.mergeId}');
    if (FileSystemEntity.typeSync(probe, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw StateError('磁盘上存在本 merge 的 probe 命名对象，放弃窗口已关闭，拒绝放弃：$probe');
    }
  }
  try {
    final cleared = await env.store.clearJournal(mergeId: journal.mergeId);
    await env.store.cleanupOwnPartFiles(mergeId: journal.mergeId);
    if (!cleared) {
      // journal 已不存在（可能并发被清理）；不把它当成功放弃的遗留。
    }
  } catch (error) {
    throw StateError('放弃清理 journal/.part 失败（journal/gate 保留，不宣称成功）：$error');
  }
  // 清内存 gate（只有仍持有的 lease 才释放；不触碰任何文件）。
  try {
    final lease = PixivLibraryMergeGate.instance.activeLease;
    if (lease != null) await lease.release();
  } catch (_) {}
  return true;
}

/// 是否有未完成的合并 journal（含损坏/不支持版本：文件存在即 true）。
bool hasPendingPixivLibraryMerge({PixivLibraryMergeOptions? options}) {
  ensurePixivLibraryMergeResumeHandlerRegistered();
  final env = _MergeEnv(options ?? const PixivLibraryMergeOptions());
  return env.store.readJournalStatusOnly().exists;
}

/// 读取全部持久合并报告（按时间倒序；损坏报告也形成 corrupt 条目，不抛不删）。
List<MergeStoredReport> readPixivLibraryMergeReports({
  PixivLibraryMergeOptions? options,
}) {
  ensurePixivLibraryMergeResumeHandlerRegistered();
  final env = _MergeEnv(options ?? const PixivLibraryMergeOptions());
  return env.store.listReports();
}

/// 读取单份报告记录：缺失/损坏/有效用 [MergeStoredReport.state] 区分，不抛。
MergeStoredReport readPixivLibraryMergeReport(
  String mergeId, {
  PixivLibraryMergeOptions? options,
}) {
  ensurePixivLibraryMergeResumeHandlerRegistered();
  final env = _MergeEnv(options ?? const PixivLibraryMergeOptions());
  if (!isValidPixivMergeId(mergeId)) {
    return MergeStoredReport(
      state: MergeReportReadState.corrupt,
      mergeId: mergeId,
      path: '',
      error: 'mergeId 不安全，拒绝读取',
    );
  }
  return env.store.readReportRecord(mergeId);
}

/// 只读读取活动 journal（完整解析；损坏不抛，用 state 区分）。
MergeJournalReadResult readPixivLibraryMergeJournal({
  PixivLibraryMergeOptions? options,
}) {
  ensurePixivLibraryMergeResumeHandlerRegistered();
  final env = _MergeEnv(options ?? const PixivLibraryMergeOptions());
  return env.store.readJournal();
}

/// 只读读取活动 journal 的轻量状态（启动/UI 恢复提示用）。
MergeJournalStatus readPixivLibraryMergeJournalStatus({
  PixivLibraryMergeOptions? options,
}) {
  ensurePixivLibraryMergeResumeHandlerRegistered();
  final env = _MergeEnv(options ?? const PixivLibraryMergeOptions());
  return env.store.readJournalStatusOnly();
}
