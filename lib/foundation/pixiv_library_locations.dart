import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import 'app.dart';
import 'download_directory_migration.dart' show kNoMediaFileName;
import 'download_media_visibility.dart';
import 'local_trash_store.dart';
import 'log.dart';
import 'local_library.dart';
import 'migration_task.dart';
import 'pixiv_library.dart';
import 'pixiv_library_merge_gate.dart';
import 'windows_rename_retry.dart';

/// M2 在迁移任务壳里的链路标识（074 P2）。
const String kPixivRootMoveTaskKind = 'pixiv_root_move';

/// 六阶段（顺序即进度顺序）。壳只持 `String stage`，这个列表是 **M2 自己的**。
const List<String> kPixivRootMoveStages = <String>[
  'preparing',
  'copy',
  'published',
  'cleaning',
  'cleaned',
  'rebased',
];

/// M2 六阶段的进度权重（单一来源）。
///
/// `copy` 是大头：0.10 → 0.86 按字节插值；之后每档只小步推进。
/// `download_settings.dart` 的 `pixivRootMoveStageProgress` 委托到这里。
const Map<String, double> kPixivRootMoveStageWeights = <String, double>{
  'preparing': 0.02,
  'copy': 0.10,
  'published': 0.86,
  'cleaning': 0.92,
  'cleaned': 0.96,
  'rebased': 0.99,
};

/// 阶段进入时的显示值；未知阶段回落 0.02。
double pixivRootMoveStageProgressValue(String stage) =>
    kPixivRootMoveStageWeights[stage] ?? 0.02;

/// 阶段进入时的用户可见文案。
///
/// `copy` 已升级为字节级进度，不再写“不细分进度”。
///
/// 078 §P0-4：`published` 不再声称"切换"，`cleaned` 才是真正的切换点 ——
/// 文案必须与后端顺序一致，否则只是把"假完成"从代码搬到 UI。
String pixivRootMoveStageLabelValue(String stage) => switch (stage) {
      'preparing' => '正在计算文件清单',
      'copy' => '正在复制',
      'published' => '正在校验新根',
      'cleaning' => '正在清理旧目录',
      'cleaned' => '正在切换下载根',
      'rebased' => '正在收尾',
      // 080 复查 should 2：失败帧的顶部文案。旧实现落到 `_ => '正在迁移'`，
      // 用户在"已失败"下面还看到"正在迁移"，自相矛盾。
      'failed' => '迁移失败',
      _ => '正在迁移',
    };

/// 发布 rename 失败次数（P2 实测记录用，078 §P0-4）。
///
/// 只自增、不改重试逻辑：`retryWindowsRename` 抛出的异常照旧 rethrow，
/// 这里只是让真机实测能读到"发布阶段重试过多少次"。
@visibleForTesting
int debugRootMovePublishRenameFailures = 0;

int _pixivRootMoveStageIndex(String stage) {
  final index = kPixivRootMoveStages.indexOf(stage);
  return index < 0 ? 0 : index;
}

File get _locations =>
    File(p.join(App.dataPath, 'pixiv_library_locations.json'));
Map<String, dynamic> _read() {
  _configureWriteBarrier();
  if (!_locations.existsSync()) {
    return {'roots': <String>[], 'redirects': <String, String>{}};
  }
  return Map<String, dynamic>.from(
      jsonDecode(_locations.readAsStringSync()) as Map);
}

void _save(Map<String, dynamic> data) {
  _locations.parent.createSync(recursive: true);
  final temp = File('${_locations.path}.part');
  temp.writeAsStringSync(jsonEncode(data), flush: true);
  temp.renameSync(_locations.path);
}

String resolvePixivLibraryRoot(String path) {
  var resolved = p.normalize(p.absolute(path));
  final redirects = _read()['redirects'] as Map;
  if (!redirects.containsKey(resolved)) return path;
  final seen = <String>{};
  while (redirects.containsKey(resolved) && seen.add(resolved)) {
    resolved = redirects[resolved] as String;
  }
  return resolved;
}

void rememberPixivLibrary(String path) {
  // 合并进行中禁止改 roots；显式 remember 才是把 destination 从
  // residualRoots 移除的唯一用户动作（在任何读取/保存之前先拒绝）。
  PixivLibraryMergeGate.ensureNoMergeInProgress(
    operation: 'rememberPixivLibrary',
  );
  PixivLibrary.onFolderRenamed = LocalTrashStore.instance.relocatePaths;
  final data = _read();
  final roots = List<String>.from(data['roots'] as List);
  final resolved = resolvePixivLibraryRoot(path);
  final incoming = PixivLibrary(resolved);
  if (incoming.registered) {
    final id = incoming.folder('root').libraryId;
    for (final previous in roots.map(resolvePixivLibraryRoot)) {
      if (p.equals(previous, resolved)) continue;
      final existing = PixivLibrary(previous);
      if (existing.registered && existing.folder('root').libraryId == id) {
        throw StateError('两个不同目录具有同一下载库身份，请使用应用迁移功能，不能直接接管整库副本');
      }
    }
  }
  if (!roots.any((r) => p.equals(r, resolved))) roots.add(resolved);
  data['roots'] = roots;
  final rawResidual = data['residualRoots'];
  if (rawResidual is List) {
    data['residualRoots'] = <String>[
      for (final value in rawResidual)
        if (value is String && value.trim().isNotEmpty)
          if (!_samePixivLocation(value, resolved)) value,
    ];
  }
  _save(data);
}

List<String> pixivLibraryRoots(String current) => {
      current,
      ...List<String>.from(_read()['roots'] as List)
          .map(resolvePixivLibraryRoot),
    }.toList();

File get _rootJournal => File(p.join(App.dataPath, 'pixiv_root_move.json'));

void _configureWriteBarrier() {
  // 与 gate 的持久 merge 判断**合取**，不是覆盖：gate 负责在 startup 安装
  // provider 并在每次 combine 后重发。未安装启动 guard 时 gate 保持 null。
  PixivLibraryMergeGate.composeRootWriteBarrier((path) {
    if (!_rootJournal.existsSync()) return false;
    try {
      final data = jsonDecode(_rootJournal.readAsStringSync()) as Map;
      return p.equals(path, data['from'] as String) ||
          p.equals(path, data['to'] as String) ||
          p.isWithin(data['from'] as String, path) ||
          p.isWithin(data['to'] as String, path);
    } catch (_) {
      return true; // An unreadable operation journal is not permission to write.
    }
  });
}

/// 当前 `redirects` 的只读快照（不修改 locations；给预检/测试/合并记录用）。
Map<String, String> redirectsSnapshot() {
  final raw = _read()['redirects'];
  if (raw is! Map) return const <String, String>{};
  return <String, String>{
    for (final entry in raw.entries)
      if (entry.key is String && entry.value is String)
        entry.key as String: entry.value as String,
  };
}

/// locations 中持久化的残留源根快照（规范绝对路径；不触发写入）。
List<String> residualPixivRootsSnapshot() {
  final raw = _read()['residualRoots'];
  if (raw is! List) return const <String>[];
  return <String>[
    for (final value in raw)
      if (value is String && value.trim().isNotEmpty)
        p.normalize(p.absolute(value)),
  ];
}

/// `path` 是否等于或位于任一 residualRoot 内（候选源根即据此退出 M1）。
/// 按规范绝对路径 + 真实路径比较；不把 residual 外的无关路径算进去。
bool isResidualPixivRoot(String path) {
  final raw = _read()['residualRoots'];
  if (raw is! List) return false;
  for (final value in raw) {
    if (value is String &&
        value.trim().isNotEmpty &&
        _isSameOrInsidePixivPath(path, value)) {
      return true;
    }
  }
  return false;
}

String _pixivLocationIdentity(String path) {
  final normalized = p.normalize(p.absolute(path));
  try {
    return p.normalize(File(normalized).resolveSymbolicLinksSync());
  } catch (_) {
    return normalized;
  }
}

bool _samePixivLocation(String a, String b) {
  final normalizedA = p.normalize(p.absolute(a));
  final normalizedB = p.normalize(p.absolute(b));
  if (p.equals(normalizedA, normalizedB)) return true;
  return p.equals(
    _pixivLocationIdentity(normalizedA),
    _pixivLocationIdentity(normalizedB),
  );
}

bool _isSameOrInsidePixivPath(String candidate, String parent) {
  final normalizedCandidate = p.normalize(p.absolute(candidate));
  final normalizedParent = p.normalize(p.absolute(parent));
  if (p.equals(normalizedParent, normalizedCandidate) ||
      p.isWithin(normalizedParent, normalizedCandidate)) {
    return true;
  }
  final realCandidate = _pixivLocationIdentity(normalizedCandidate);
  final realParent = _pixivLocationIdentity(normalizedParent);
  return p.equals(realParent, realCandidate) ||
      p.isWithin(realParent, realCandidate);
}

String _resolveWithRedirects(
  Map<String, String> redirects,
  String path,
) {
  final normalized = <String, String>{};
  for (final entry in redirects.entries) {
    normalized[p.normalize(p.absolute(entry.key))] = entry.value;
  }
  var resolved = p.normalize(p.absolute(path));
  final seen = <String>{};
  while (seen.add(resolved)) {
    String? next;
    for (final entry in normalized.entries) {
      if (p.equals(entry.key, resolved)) {
        next = entry.value;
        break;
      }
    }
    if (next == null) break;
    resolved = p.normalize(p.absolute(next));
  }
  return resolved;
}

String? _registeredPixivLibraryId(String root) {
  final library = PixivLibrary(p.normalize(p.absolute(root)));
  if (!library.registered) return null;
  return library.folder('root').libraryId;
}

/// `applyPixivMergeRootCutover` 写入后的只读结果摘要（journal/报告可存）。
class PixivMergeRootCutoverResult {
  const PixivMergeRootCutoverResult({
    required this.sourceRoot,
    required this.targetRoot,
    required this.roots,
    required this.redirects,
    required this.residualRoots,
  });

  final String sourceRoot;
  final String targetRoot;
  final List<String> roots;
  final Map<String, String> redirects;
  final List<String> residualRoots;

  Map<String, Object?> toJson() => <String, Object?>{
        'sourceRoot': sourceRoot,
        'targetRoot': targetRoot,
        'roots': roots,
        'redirects': redirects,
        'residualRoots': residualRoots,
      };
}

/// 合并核心的切根 locations 提交（计划 126 §8.4）。只能由当前 gate lease
/// （hold）调用：先验证源/目标/roots/redirects/库身份，再一次原子写
/// `pixiv_library_locations.json`（roots 去源加目标、仅移除源相关 redirect、
/// 追加 residualRoots，**绝不新增 from→to redirect**）。
///
/// 成功写入后若提供 [applySettings]，按顺序调用它写 `settings[146]`（D 的
/// 回调可在此之前写入 journal `cutoverLocationsWritten`）；回调抛错时
/// locations 已写、不回滚，由 D 保留 journal 按恢复流程重写 settings。
///
/// 发现 target 是 redirect key、target 解析不到自身、其它 root/redirect 指向
/// target 或携带 targetLibraryId、源目标同 libraryId 等阻塞项时在写盘前抛
/// `StateError`，不静默删其它副本/别名。
Future<PixivMergeRootCutoverResult> applyPixivMergeRootCutover({
  required PixivLibraryMergeLease lease,
  required String sourceRoot,
  required String targetRoot,
  required String targetLibraryId,
  FutureOr<void> Function(String targetRoot)? applySettings,
}) async {
  PixivLibraryMergeGate.validateCutoverLease(
    lease,
    sourceRoot: sourceRoot,
    targetRoot: targetRoot,
  );
  final source = p.normalize(p.absolute(sourceRoot));
  final target = p.normalize(p.absolute(targetRoot));
  if (p.equals(source, target)) {
    throw StateError('合并切根的源根与目标根相同，拒绝写入');
  }
  final data = _read();
  final rawRoots = data['roots'];
  if (rawRoots is! List) {
    throw StateError('pixiv_library_locations.json 的 roots 不是列表，拒绝切根');
  }
  final roots = <String>[];
  for (final entry in rawRoots) {
    if (entry is! String) {
      throw StateError('pixiv_library_locations.json 的 roots 含非字符串条目，拒绝切根');
    }
    roots.add(entry);
  }
  final rawRedirects = data['redirects'];
  if (rawRedirects is! Map) {
    throw StateError('pixiv_library_locations.json 的 redirects 不是对象，拒绝切根');
  }
  final redirects = <String, String>{};
  for (final entry in rawRedirects.entries) {
    if (entry.key is! String || entry.value is! String) {
      throw StateError('pixiv_library_locations.json 的 redirects 含非法条目，拒绝切根');
    }
    redirects[entry.key as String] = entry.value as String;
  }
  final rawResidual = data['residualRoots'];
  final residual = <String>[];
  if (rawResidual != null) {
    if (rawResidual is! List) {
      throw StateError(
          'pixiv_library_locations.json 的 residualRoots 不是列表，拒绝切根');
    }
    for (final entry in rawResidual) {
      if (entry is! String) {
        throw StateError(
            'pixiv_library_locations.json 的 residualRoots 含非字符串条目，拒绝切根');
      }
      residual.add(entry);
    }
  }

  // target 不能是任何 redirect key（不论值指向哪里）；也不能被解析到别处。
  for (final key in redirects.keys) {
    if (p.equals(p.normalize(p.absolute(key)), target)) {
      throw StateError('目标根当前是 redirects 的 key，拒绝切根：$target');
    }
  }
  final resolvedTarget = resolvePixivLibraryRoot(target);
  if (!p.equals(p.normalize(p.absolute(resolvedTarget)), target)) {
    throw StateError(
      '目标根未能解析到自身（可能被 redirect 指向别处），拒绝切根：$target -> $resolvedTarget',
    );
  }
  final targetLibrary = PixivLibrary(target);
  if (!targetLibrary.registered) {
    throw StateError('目标根不是已注册的 Pixiv 库，拒绝切根：$target');
  }
  final actualTargetLibraryId = targetLibrary.folder('root').libraryId;
  if (actualTargetLibraryId != targetLibraryId) {
    throw StateError('目标 Pixiv 库身份与预期不一致，拒绝切根：$target');
  }
  final sourceLibrary = PixivLibrary(source);
  if (!sourceLibrary.registered) {
    throw StateError('源根不是已注册的 Pixiv 库，拒绝切根：$source');
  }
  final actualSourceLibraryId = sourceLibrary.folder('root').libraryId;
  if (actualSourceLibraryId == targetLibraryId) {
    throw StateError('源根与目标根是同一 Pixiv 库身份（不同目录），拒绝切根');
  }

  // roots：只删除解析到源根的条目与 target 的重复项；任何其它指向 target
  // 的路径/同 libraryId 副本都停止，不静默删除。
  final keptRoots = <String>[];
  for (final rawRoot in roots) {
    final candidate = p.normalize(p.absolute(rawRoot));
    final resolved = _resolveWithRedirects(
      redirects,
      candidate,
    );
    final sourceRelated =
        p.equals(candidate, source) || _samePixivLocation(resolved, source);
    if (sourceRelated) continue;
    final isTargetLexical = p.equals(candidate, target);
    if (!isTargetLexical &&
        (p.equals(resolved, target) ||
            _samePixivLocation(candidate, target) ||
            _samePixivLocation(resolved, target))) {
      throw StateError(
        'roots 中存在除目标自身外仍指向目标根的条目，拒绝切根：$rawRoot -> $resolved',
      );
    }
    if (!isTargetLexical) {
      final libraryId = _registeredPixivLibraryId(candidate);
      if (libraryId != null && libraryId == targetLibraryId) {
        throw StateError(
          'roots 中存在与目标同 libraryId 的其它目录，拒绝切根：$rawRoot',
        );
      }
      keptRoots.add(rawRoot);
    }
  }
  final rootsNew = <String>[...keptRoots, target];

  // redirects：只删“key 本身/解析到源根，或 value 本身/解析到源根”的项；
  // 其余必须保留，且删除后不得存在任何指向目标的其它 key/value。
  final retainedRedirects = <String, String>{};
  for (final entry in redirects.entries) {
    final key = entry.key;
    final value = entry.value;
    final keySourceRelated = p.equals(
          p.normalize(p.absolute(key)),
          source,
        ) ||
        _samePixivLocation(
          _resolveWithRedirects(redirects, key),
          source,
        );
    final valueSourceRelated = p.equals(
          p.normalize(p.absolute(value)),
          source,
        ) ||
        _samePixivLocation(
          _resolveWithRedirects(redirects, value),
          source,
        );
    if (keySourceRelated || valueSourceRelated) continue;
    retainedRedirects[key] = value;
  }
  final redirectsNew = <String, String>{};
  for (final entry in retainedRedirects.entries) {
    final originalResolved = _resolveWithRedirects(redirects, entry.key);
    final resolvedAfterRemoval =
        _resolveWithRedirects(retainedRedirects, entry.key);
    if (p.equals(originalResolved, resolvedAfterRemoval)) {
      redirectsNew[entry.key] = entry.value;
    } else {
      // 保留项原链经过被删的 source 相关中转项：按规范化后的最终解析值
      // 展开保留该无关 alias，不留下悬空 redirect，也不静默丢弃映射。
      // 展开后若指向目标根，下方“其它 redirect 指向目标”检查会保守拒绝切根。
      redirectsNew[entry.key] = p.normalize(p.absolute(originalResolved));
    }
  }
  for (final entry in redirectsNew.entries) {
    final key = entry.key;
    final value = entry.value;
    final keyResolved = _resolveWithRedirects(redirectsNew, key);
    final valueResolved = _resolveWithRedirects(redirectsNew, value);
    if (p.equals(p.normalize(p.absolute(key)), target) ||
        _samePixivLocation(keyResolved, target) ||
        _samePixivLocation(valueResolved, target)) {
      throw StateError(
        '删除源相关 redirect 后仍有条目指向目标根，拒绝切根：$key -> $value',
      );
    }
  }
  // 删除源相关 redirect 后再确认保留 roots 不因解析链变化而指向目标。
  for (final rawRoot in keptRoots) {
    final resolved = _resolveWithRedirects(
      redirectsNew,
      rawRoot,
    );
    if (p.equals(p.normalize(p.absolute(rawRoot)), target) ||
        _samePixivLocation(resolved, target)) {
      throw StateError('roots 中的条目在清理 redirect 后指向目标根，拒绝切根：$rawRoot');
    }
  }

  final residualNew = <String>[...residual];
  if (!residualNew.any((entry) => _samePixivLocation(entry, source))) {
    residualNew.add(source);
  }
  final updated = Map<String, dynamic>.from(data)
    ..['roots'] = rootsNew
    ..['redirects'] = redirectsNew
    ..['residualRoots'] = residualNew;
  _save(updated);
  final result = PixivMergeRootCutoverResult(
    sourceRoot: source,
    targetRoot: target,
    roots: List<String>.unmodifiable(rootsNew),
    redirects: Map<String, String>.unmodifiable(redirectsNew),
    residualRoots: List<String>.unmodifiable(residualNew),
  );
  if (applySettings != null) {
    await applySettings(target);
  }
  return result;
}

void _saveRootJournal(File file, Map<String, dynamic> data) {
  file.parent.createSync(recursive: true);
  final temporary = File('${file.path}.part');
  temporary.writeAsStringSync(jsonEncode(data), flush: true);
  temporary.renameSync(file.path);
}

void _validateRootMove(String from, String to) {
  if (!p.isAbsolute(from) ||
      !p.isAbsolute(to) ||
      p.equals(from, to) ||
      p.equals(from, App.dataPath) ||
      p.isWithin(from, App.dataPath) ||
      p.equals(to, App.dataPath) ||
      p.isWithin(to, App.dataPath) ||
      p.isWithin(from, to) ||
      p.isWithin(to, from)) {
    throw StateError('下载根迁移路径不安全或互相包含');
  }
  for (final path in [from, to]) {
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw StateError('不能以链接作为迁移根');
    }
  }
}

Future<void> relocatePixivLibrary(String from, String to,
    {void Function(String stage)? afterStage}) async {
  PixivLibraryMergeGate.ensureNoMergeInProgress(
    operation: 'relocatePixivLibrary',
  );
  _configureWriteBarrier();
  from = p.normalize(p.absolute(resolvePixivLibraryRoot(from)));
  to = p.normalize(p.absolute(to));
  if (p.equals(from, to)) return;
  _validateRootMove(from, to);
  final library = PixivLibrary(from);
  await library.exclusive(() async {
    if (_rootJournal.existsSync()) throw StateError('有未完成的根迁移，请使用继续迁移');
    if (library.pending().isNotEmpty ||
        library.hasActiveWrites ||
        library
            .folders()
            .any((f) => PixivLibrary.hasPendingDownloads?.call(f) == true)) {
      throw StateError('请先处理未完成下载或文件操作，再迁移下载根');
    }
    if (Directory(to).existsSync() && Directory(to).listSync().isNotEmpty) {
      throw StateError('目标目录已有内容，请选择空目录；不会覆盖或合并现有库');
    }
    final data = <String, dynamic>{
      'from': from,
      'to': to,
      'libraryId': library.folder('root').libraryId,
      'temporary': '$to.pixiv_pending_${const Uuid().v4()}',
      'stage': 'preparing',
    };
    // Block application writers before computing the source snapshot.
    _saveRootJournal(_rootJournal, data);
    afterStage?.call('preparing');
    // 074 P2：M2 的六阶段映射成统一 MigrationProgress（`stages` 单位）。
    // 066 已把 `afterStage` 接到 `PixivRootMoveDialog`，这里只做上报，不改 UI。
    final task = MigrationTaskController.instance.begin(
      kind: kPixivRootMoveTaskKind,
      source: from,
      target: to,
      total: kPixivRootMoveStages.length,
      unit: MigrationUnit.stages,
    );
    _reportRootMoveStage('preparing');
    try {
      await _finishRelocation(_rootJournal, data, afterStage: afterStage);
      task.finish();
    } catch (e) {
      task.fail(e);
      rethrow;
    }
  }, allowRootMigration: true);
}

/// 上报 M2 的阶段进度；没有 M2 任务在跑时是 no-op。
///
/// `copy` 段用字节插值：`0.10 + (0.86-0.10) * byteFraction`；其它阶段直接取
/// 阶段权重。`totalBytes <= 0` 时 copy 段仍给 0.10（阶段起点），不是不确定态。
void _reportRootMoveStage(
  String stage, {
  int processedBytes = 0,
  int totalBytes = 0,
  String currentEntry = '',
  int currentEntryBytes = 0,
  int currentEntryTotalBytes = 0,
  int? completedFiles,
  int? totalFiles,
}) {
  final start = pixivRootMoveStageProgressValue(stage);
  final end =
      stage == 'copy' ? pixivRootMoveStageProgressValue('published') : start;
  final byteFraction =
      totalBytes > 0 ? (processedBytes / totalBytes).clamp(0.0, 1.0) : 0.0;
  final fileProgress = completedFiles != null && totalFiles != null;
  final reportedCompleted = completedFiles ?? 0;
  final reportedTotal = totalFiles ?? 0;
  final fileFraction = reportedTotal > 0
      ? (reportedCompleted / reportedTotal).clamp(0.0, 1.0)
      : 0.0;
  final overall = stage == 'copy'
      ? start + (end - start) * byteFraction
      : stage == 'cleaning' && fileProgress
          ? start +
              (pixivRootMoveStageProgressValue('cleaned') - start) *
                  fileFraction
          : start;
  MigrationTaskController.instance.reportForKind(
    kPixivRootMoveTaskKind,
    MigrationProgress(
      stage: stage,
      completed: fileProgress
          ? (reportedTotal > 0
              ? reportedCompleted.clamp(0, reportedTotal)
              : reportedCompleted)
          : _pixivRootMoveStageIndex(stage),
      total: fileProgress ? reportedTotal : kPixivRootMoveStages.length,
      currentEntry: currentEntry,
      unit: fileProgress
          ? MigrationUnit.files
          : (stage == 'copy' ? MigrationUnit.bytes : MigrationUnit.stages),
      processedBytes: processedBytes,
      totalBytes: totalBytes,
      currentEntryBytes: currentEntryBytes,
      currentEntryTotalBytes: currentEntryTotalBytes,
      overallFraction: overall,
    ),
  );
}

bool get hasPendingPixivRootMove => _rootJournal.existsSync();

/// 未完成的下载根迁移；没有则 null。**纯只读**，不写盘、不改任何状态。
///
/// ## 与 [hasPendingPixivRootMove] 的分工（判据不同，不能互相替代）
///
/// - [hasPendingPixivRootMove] 只看文件**存在**，所以 JSON 坏了它仍为 true
///   —— 「要不要提示用户"有未完成迁移"」必须用它（宁可提示也不要漏）；
/// - 本 getter 会把 json 读出来，解析失败时返回 `null`
///   —— 「续跑时拿 `to`」用它；拿不到就不盲写 settings，
///   直接让 `resumePixivRootMove()` 自己按 journal 走。
///
/// 调用方必须把返回值按**可空**处理，**不得**写 `pending!.to`。
({String from, String to, String stage})? get pendingPixivRootMove {
  if (!_rootJournal.existsSync()) return null;
  try {
    final data = jsonDecode(_rootJournal.readAsStringSync()) as Map;
    return (
      from: data['from'] as String,
      to: data['to'] as String,
      stage: data['stage'] as String,
    );
  } catch (_) {
    return null; // 读不出来就当没有；真正的"有"由 hasPendingPixivRootMove 判定
  }
}

Future<void> resumePixivRootMove(
    {void Function(String stage)? afterStage}) async {
  PixivLibraryMergeGate.ensureNoMergeInProgress(
    operation: 'resumePixivRootMove',
  );
  _configureWriteBarrier();
  if (!_rootJournal.existsSync()) return;
  final data = Map<String, dynamic>.from(
      jsonDecode(_rootJournal.readAsStringSync()) as Map);
  await PixivLibrary(data['from'] as String).exclusive(() async {
    if (!_rootJournal.existsSync()) return;
    final current = Map<String, dynamic>.from(
        jsonDecode(_rootJournal.readAsStringSync()) as Map);
    // 074 P2：续跑同样上报（初始阶段取 journal 里记录的那个）。
    final task = MigrationTaskController.instance.begin(
      kind: kPixivRootMoveTaskKind,
      source: current['from'] as String,
      target: current['to'] as String,
      total: kPixivRootMoveStages.length,
      unit: MigrationUnit.stages,
    );
    _reportRootMoveStage(current['stage'] as String? ?? 'preparing');
    try {
      await _finishRelocation(_rootJournal, current, afterStage: afterStage);
      task.finish();
    } catch (e) {
      task.fail(e);
      rethrow;
    }
  }, allowRootMigration: true);
}

Future<void> _finishRelocation(File journal, Map<String, dynamic> data,
    {void Function(String stage)? afterStage}) async {
  final from = data['from'] as String,
      to = data['to'] as String,
      temp = data['temporary'] as String;
  _validateRootMove(from, to);
  if (!p.equals(p.dirname(temp), p.dirname(to)) ||
      !p.basename(temp).startsWith('${p.basename(to)}.pixiv_pending_') ||
      !const [
        'preparing',
        'copy',
        'published',
        'cleaning',
        'cleaned',
        'rebased'
      ].contains(data['stage'])) {
    throw StateError('迁移日志路径或阶段无效，已保留两边资料');
  }
  // copy 段最后一次字节值；必须在 `stage('published')` 之前由 onBytes 更新完。
  var lastCopyProcessed = 0;
  var lastCopyTotal = 0;
  var lastCopyCompletedFiles = 0;
  var lastCopyTotalFiles = 0;

  void stage(String value) {
    data['stage'] = value;
    _saveRootJournal(journal, data);
    afterStage?.call(value);
    // 非 copy 阶段保留最后一次 copy 的字节值，禁止归零把速度/已处理字节清掉。
    _reportRootMoveStage(
      value,
      processedBytes: lastCopyProcessed,
      totalBytes: lastCopyTotal,
    );
  }

  if (data['stage'] == 'preparing') {
    data['snapshot'] = await PixivLibrary.snapshotOf(
      from,
      includeDigest: false,
      onProgress: (scanned, current) {
        _reportRootMoveStage(
          'preparing',
          completedFiles: scanned,
          totalFiles: 0,
          currentEntry: current,
        );
      },
    );
    stage('copy');
  }
  final snapshot = Map<String, dynamic>.from(data['snapshot'] as Map);
  final snapshotFiles = snapshot['files'] as Map;
  lastCopyTotalFiles = snapshotFiles.length;
  lastCopyTotal = snapshotFiles.values.fold<int>(0, (sum, value) {
    final size = ((value as Map)['size'] as num?)?.toInt() ?? 0;
    return sum + size;
  });
  if (data['stage'] == 'copy') {
    // 保留（**不能删**）：`stage == 'copy'` 时"目标已完整 → 跳过整段复制"的
    // 唯一判据（:279 为真则 :280-289 全部跳过）。删了会让每次续跑都重搬整个下载根。
    //
    // 判据允许根级 `.nomedia`：复制期我们把它写进了 staging 根，发布 rename
    // 之后它就是 `to/.nomedia`。中途被杀时 journal 还停在 `copy`，必须把它
    // 当成"复制已完成"，否则会撞上"迁移目标内容冲突"。
    if (!await _matchesSnapshotAllowingRootMarker(to, snapshot)) {
      if (Directory(to).existsSync() && Directory(to).listSync().isNotEmpty) {
        throw StateError('迁移目标内容冲突');
      }
      // 复制期间 staging 就是"未来的目标目录"（发布 rename 后它变成 `to`）。
      // 必须先把扫描隔离标记写进 staging 根：否则从第一个文件落地起
      // MediaScanner 就在索引这棵子树，等复制完再补已经晚了。
      await _writeStagingMarker(temp);
      // 新迁移快照只按文件大小校验，复制走共享 copy kernel；旧 journal
      // 若带摘要则由 copySnapshot 自动兼容原来的严格校验。
      _reportRootMoveStage(
        'copy',
        processedBytes: 0,
        totalBytes: lastCopyTotal,
        completedFiles: 0,
        totalFiles: lastCopyTotalFiles,
      );
      final written = await PixivLibrary.copySnapshot(
        from,
        temp,
        snapshot,
        reportEveryFileCompletion: false,
        onBytes: (processed, total, file, currentBytes, currentTotal) {
          lastCopyProcessed = processed;
          lastCopyTotal = total;
          _reportRootMoveStage(
            'copy',
            processedBytes: processed,
            totalBytes: total,
            currentEntry: file,
            currentEntryBytes: currentBytes,
            currentEntryTotalBytes: currentTotal,
            completedFiles: lastCopyCompletedFiles,
            totalFiles: lastCopyTotalFiles,
          );
        },
        onFiles: (completed, total) {
          lastCopyCompletedFiles = completed;
          lastCopyTotalFiles = total;
        },
      );
      if (!PixivLibrary.snapshotMatches(snapshot, written)) {
        throw StateError('下载根副本校验失败');
      }
      if (Directory(to).existsSync()) await Directory(to).delete();
      // 078 §P0-4：只计数、不改重试逻辑（P2 实测读 `debugRootMovePublishRenameFailures`）。
      try {
        await retryWindowsRename(() => Directory(temp).rename(to));
      } catch (_) {
        debugRootMovePublishRenameFailures++;
        rethrow;
      }
    }
    // 发布后标记已经变成 `to/.nomedia`。`cleaning` 段的
    // `matchesSnapshot(to, snapshot)` 会把任何多余文件判成"目标已变化或缺失"，
    // 所以必须在进入 `cleaning` **之前**撤掉复制期标记；最终标记仍由
    // `cleaned` 段的 `applyRoot(to)` 落。
    await _removeStagingMarker(temp, to, snapshot);
    stage('published');
  }
  if (data['stage'] == 'published') {
    // 078 §P0-4：**这里不再写 `roots`/`redirects`，也不再动 trash。**
    //
    // 旧实现在这一步就切根：`cleaning` 一旦失败，`roots` 已指向新根，用户看到
    // "已迁移"、旧根却还占着双倍空间 —— 假完成。现在只把"发布已完成"记进
    // journal，真正的根切换放到 `cleaned`（`removeSnapshot` 成功之后）。
    // 目标是否完整由 `copy` 段预检（:349）与 `cleaning` 段的
    // `matchesSnapshot` 双重确认，这里不需要再读一遍（074 P1-1 已删的那两遍）。
    stage('cleaning');
  }
  if (data['stage'] == 'cleaning') {
    // 078 §P0-4：**目标库身份校验前移到这里**（`removeSnapshot` 之前）。
    //
    // 身份坏了还删源 = 目标是一份"别人的库"，删完就再也找不回。旧实现把校验
    // 放在 `cleaned`，那时源已经删完了，校验失败只能报错、无法挽回。
    _validateTargetLibraryIdentity(data, to);
    // Required on every resume, including when source cleanup was interrupted.
    // 保留（**不能删**）：从 `cleaning` 续跑时 `copy`/`published` 段整段跳过，
    // 这里是那条路径上**唯一**的目标检查（074 §8 R10）。删了等于"目标已坏还删源"。
    if (!await PixivLibrary.matchesSnapshot(to, snapshot)) {
      throw StateError('迁移目标已变化或缺失，停止清理并保留源资料');
    }
    final totalFiles = (snapshot['files'] as Map).length;
    _reportRootMoveStage(
      'cleaning',
      processedBytes: lastCopyProcessed,
      totalBytes: lastCopyTotal,
      completedFiles: 0,
      totalFiles: totalFiles,
    );
    await PixivLibrary.removeSnapshot(
      from,
      snapshot,
      onProgress: (deleted) {
        _reportRootMoveStage(
          'cleaning',
          processedBytes: lastCopyProcessed,
          totalBytes: lastCopyTotal,
          completedFiles: deleted,
          totalFiles: totalFiles,
        );
      },
    );
    stage('cleaned');
  }
  if (data['stage'] == 'cleaned') {
    // 再次校验（幂等）：`cleaned` 段本身可重入，重入时目标仍须是同一个库。
    _validateTargetLibraryIdentity(data, to);
    // 078 §P0-4：**真正的"切换下载根"发生在这里**。
    //
    // 顺序固定：先写 `roots`/`redirects`（用户可见的"已迁移"开关），
    // 再 `LocalTrashStore.relocatePaths`（trash 记录跟着根走），
    // 最后 `relocateJournalPaths`（改 db 里的历史路径）。
    // `redirects.remove(to)` 的现有行为保持不变（078 R-P0-4d）：
    // 目标自身不能再作为某条 redirect 的源，否则会解析成环。
    final locations = _read();
    final redirects = Map<String, dynamic>.from(locations['redirects'] as Map);
    redirects.remove(to);
    redirects[from] = to;
    locations['redirects'] = redirects;
    locations['roots'] = {
      ...List<String>.from(locations['roots'] as List)
          .where((r) => !p.equals(r, from)),
      to,
    }.toList();
    _save(locations);
    // 080 复查 must-fix 1/2：**这里**才补写目标根的 `.nomedia`。
    //
    // 为什么不能更早：`copy` 段有 `matchesSnapshot(to, snapshot)` 校验，复制前
    // 往目标根写任何文件都会多出一个条目 → 判「迁移目标内容冲突」（080 R1）。
    // 为什么不能更晚：`rebased` 之后就删 journal 了，失败没有重试点。
    //
    // 这里只写标记（`hideRoot` 不会删索引行：删行可能连文件一起删，目标根刚
    // rebase 完正是最不能动的时刻），随后单独通知 MediaStore 忘掉**旧根**的
    // 残留行 —— 旧根内容此刻已经确认不在，语义安全。
    final media = DownloadMediaVisibility.instance;
    await media.load();
    if (!await media.applyRoot(to)) {
      LogManager.addLog(
          LogLevel.warning, 'PixivRootMove', '相册隔离未生效（目标根）：${p.basename(to)}');
    }
    await media.forgetRoot(from);
    // roots 切换后才重定位 trash：`cleaning` 失败时 trash 仍指旧根，
    // `hiddenIndex` 继续隐藏旧根里的已删作品，不会因为旧根还在而"复活"。
    LocalTrashStore.instance.relocatePaths(from, to);
    await LocalLibraryManager().rebindVerifiedCoverRoot(from, to);
    final target = PixivLibrary(to);
    // Rewriting journal paths changes DB bytes. Source cleanup must never run
    // again after this point, even if the process stops before journal removal.
    target.relocateJournalPaths(from, to);
    stage('rebased');
  }
  if (data['stage'] == 'rebased') journal.deleteSync();
}

/// 目标下载库身份校验（078 §P0-4：在 `removeSnapshot` 之前调用）。
///
/// 判据与旧 `cleaned` 段完全一致：目标必须已注册，且 `libraryId` 与 journal
/// 记录的一致（journal 里没有 `libraryId` 的旧记录只校验"已注册"）。
void _validateTargetLibraryIdentity(Map<String, dynamic> data, String to) {
  final target = PixivLibrary(to);
  if (!target.registered ||
      (data['libraryId'] != null &&
          target.folder('root').libraryId != data['libraryId'])) {
    throw StateError('目标下载库身份失效，保留迁移日志');
  }
}

/// 复制期把 `.nomedia` 写进 staging 根。
///
/// staging 与 `to` 同父目录：MediaScanner 不会因为"它还没发布"就跳过它，
/// 从第一个文件落地起就会开始索引。标记必须在 `copySnapshot` 之前就在。
///
/// 写不进去只记日志（与 [DownloadMediaVisibility] 的"静默降级"一致）：
/// 一个标记失败不该让整次迁移失败；最坏情况就是复制期被扫，与改动前相同。
Future<void> _writeStagingMarker(String staging) async {
  try {
    final dir = Directory(staging);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final marker = File(p.join(staging, kNoMediaFileName));
    if (!await marker.exists()) {
      await marker.writeAsString('', flush: false);
    }
  } catch (e) {
    LogManager.addLog(LogLevel.warning, 'PixivRootMove',
        '复制期 .nomedia 写入失败：${p.basename(staging)}（$e）');
  }
}

/// 撤掉复制期标记（发布 rename 之后它已经在 `to` 里）。
///
/// **快照本身就含 `.nomedia` 时不能删**：那是源根上次迁移留下的内容，
/// `cleaning` 段的 `matchesSnapshot` 期望它在 `to` 里；删掉 = 迁移卡在
/// "目标已变化或缺失"。只撤我们临时加的那一份。
Future<void> _removeStagingMarker(
    String staging, String to, Map<String, dynamic> snapshot) async {
  final files = snapshot['files'] as Map? ?? const <String, Object?>{};
  if (files.containsKey(kNoMediaFileName)) {
    return;
  }
  for (final root in <String>[staging, to]) {
    try {
      final marker = File(p.join(root, kNoMediaFileName));
      if (await marker.exists()) {
        await marker.delete();
      }
    } catch (e) {
      // 删不掉会让 `cleaning` 的 `matchesSnapshot` 判"目标已变化"并停住
      // （源保留）—— 失败安全，但必须留下可查的证据。
      LogManager.addLog(LogLevel.warning, 'PixivRootMove',
          '撤掉复制期 .nomedia 失败：${p.basename(root)}（$e）');
    }
  }
}

/// `path` 是否已是 [snapshot] 的完整副本，**允许根级 `.nomedia`**。
///
/// 复制期标记会在发布后出现在 `to` 根上。它与 `snapshotOf` 的差异只有这一条：
/// 根级 `.nomedia` 从两侧都剔除后再比。其余（文件集、size、目录集，以及旧
/// journal 存在时的 sha256）仍走 [PixivLibrary.snapshotMatches]，不另写一套判等。
Future<bool> _matchesSnapshotAllowingRootMarker(
    String path, Map<String, dynamic> snapshot) async {
  try {
    final expected = Map<String, dynamic>.from(snapshot);
    expected['files'] = Map<String, dynamic>.from(snapshot['files'] as Map)
      ..remove(kNoMediaFileName);
    final expectedFiles = expected['files'] as Map;
    final includeDigest = expectedFiles.isNotEmpty &&
        expectedFiles.values.every((value) =>
            value is Map &&
            value['sha256'] is String &&
            (value['sha256'] as String).isNotEmpty);
    final actual = await PixivLibrary.snapshotOf(
      path,
      includeDigest: includeDigest,
    );
    (actual['files'] as Map).remove(kNoMediaFileName);
    return PixivLibrary.snapshotMatches(expected, actual);
  } catch (_) {
    return false;
  }
}

/// M2 的续跑入口（074 P2 的 Checkpoint）。
///
/// 判据与设置页/下载文件夹页的入口共用 [hasPendingPixivRootMove]（只看 journal
/// 文件存在），不另立一套 —— JSON 损坏时宁可提示也不要漏。
class PixivRootMoveCheckpoint implements MigrationCheckpoint {
  const PixivRootMoveCheckpoint({this.applySettings, this.resumeOverride});

  /// settings[146] 的写入回调；由 composition root 注入，避免本文件直接
  /// import `base.dart`（已有传递环，Dart 允许但不新增直接依赖）。
  final Future<void> Function(String to)? applySettings;

  /// 测试 seam：模拟 journal 在 capture 后消失。
  final Future<void> Function()? resumeOverride;

  @override
  String get kind => kPixivRootMoveTaskKind;

  @override
  Future<bool> hasPending() async => hasPendingPixivRootMove;

  @override
  Future<void> resume() async {
    if (MigrationTaskController.instance.isRunning) {
      throw StateError('有迁移任务正在运行，请稍后重试');
    }
    // 必须在 resume 前存住：`_finishRelocation` 的 `rebased` 会删 journal。
    final pending = pendingPixivRootMove;
    await (resumeOverride ?? resumePixivRootMove)();
    if (pending == null) return; // journal 损坏：不写设置，由 panel 提示手动核对
    final destination = PixivLibrary(resolvePixivLibraryRoot(pending.to));
    if (!destination.registered) {
      LogManager.addLog(LogLevel.warning, 'PixivRootMoveCheckpoint',
          '目标库未就绪，跳过 settings 写入：${pending.to}');
      return; // journal 已消失/目标未就绪：不 initialize、不写 settings
    }
    // 与设置页 `_resumePixivRootMove` 对齐：先初始化目标库并登记根，再写 settings。
    try {
      await destination.initialize();
      rememberPixivLibrary(destination.root);
    } catch (e) {
      // 迁移已成功，初始化/登记失败不阻断 settings 写入；必须记录，不能静默。
      LogManager.addLog(LogLevel.warning, 'PixivRootMoveCheckpoint',
          'initialize/remember 失败：$e');
    }
    await applySettings?.call(pending.to);
  }
}
