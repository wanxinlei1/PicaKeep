/// 旧版探索封面的路径保护表，仅用于兼容已有缓存。
/// 新封面通过 CoverCache 的作品关联和分类保留申请管理，不再新增路径 pin。
/// 无法恢复旧索引时保守保护其目录，只有明确解除旧保护才放弃未知记录。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:picakeep/foundation/app.dart';
import 'package:path/path.dart' as p;

class OnlineCoverPinStore {
  OnlineCoverPinStore._([String? fileOverride]) : _fileOverride = fileOverride;

  static final OnlineCoverPinStore instance = OnlineCoverPinStore._();

  /// 测试专用构造：传入临时文件路径，避免依赖全局 [App.cachePath]。
  @visibleForTesting
  static OnlineCoverPinStore forTesting(String filePath) =>
      OnlineCoverPinStore._(filePath);

  final String? _fileOverride;

  /// 内存缓存：已 pin 的路径集合（归一化后的路径）。null 表示尚未从磁盘加载。
  Set<String>? _cache;
  Future<Set<String>>? _loading;
  String? _loadedFile;
  bool _unresolvedIndex = false;
  int _loadEpoch = 0;

  /// 索引损坏、格式不完整或不可读时，不能把未知记录解释为空表。
  bool get hasUnresolvedIndex => _unresolvedIndex;

  String get _filePath =>
      _fileOverride ??
      '${App.cachePath}${Platform.pathSeparator}online_images'
          '${Platform.pathSeparator}pinned_covers.json';

  String? get _availableFilePath {
    try {
      return _filePath;
    } catch (_) {
      // 纯文件工具可以在 App 尚未初始化时使用，此时没有应用旧索引可保护。
      return null;
    }
  }

  /// 路径归一化：Windows 下转小写并统一斜杠，其余平台保持原样。
  String _key(String path) {
    if (Platform.isWindows) {
      return path.toLowerCase().replaceAll('\\', '/');
    }
    return path;
  }

  Future<Set<String>> _load() async {
    final available = _availableFilePath;
    if (available == null) return const {};
    final filePath = _key(p.normalize(p.absolute(available)));
    if (_loadedFile == filePath) {
      if (_loading != null) return _loading!;
      if (_cache != null) return _cache!;
    }
    _loadedFile = filePath;
    _cache = null;
    _unresolvedIndex = false;
    return _loading = _read(filePath, ++_loadEpoch);
  }

  Future<Set<String>> _read(String filePath, int epoch) async {
    var paths = <String>{};
    var unresolved = false;
    try {
      var file = File(filePath);
      var type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        file = File('$filePath.part');
        type = await FileSystemEntity.type(file.path, followLinks: false);
      }
      if (type != FileSystemEntityType.notFound) {
        if (type != FileSystemEntityType.file) throw const FormatException();
        final raw = jsonDecode(await file.readAsString());
        if (raw is! List) throw const FormatException();
        unresolved = raw.any((e) => e is! String || !p.isAbsolute(e));
        paths = {
          for (final e in raw)
            if (e is String) _key(e)
        };
      }
    } catch (_) {
      unresolved = true;
    }
    if (_loadEpoch == epoch) {
      _cache = paths;
      _unresolvedIndex = unresolved;
      _loading = null;
    }
    return paths;
  }

  Future<void> _flush() async {
    if (_unresolvedIndex) return;
    try {
      final file = File(_filePath);
      await file.parent.create(recursive: true);
      final part = File('${file.path}.part');
      await part.writeAsString(
        jsonEncode((_cache ?? <String>{}).toList()),
        flush: true,
      );
      await part.rename(file.path);
    } catch (_) {}
  }

  /// 返回当前 pin 表（已从磁盘加载的副本）。
  Future<Set<String>> pinnedPaths() async {
    return Set<String>.unmodifiable(await _load());
  }

  /// 同步版本，供 isolate 调用方使用：仅在已调用过 [pinnedPaths] 或 [pin] /
  /// [pinAll] 之后有效，否则返回空集。
  Set<String> pinnedPathsSync() =>
      Set<String>.unmodifiable(_cache ?? const <String>{});

  /// 检查 [diskPath] 是否被 pin（使用内存缓存，不走磁盘 IO）。
  bool isPinned(String diskPath) =>
      (_cache ?? const <String>{}).contains(_key(diskPath));

  /// 旧图片和配套网络元数据一起保护，索引本身不进入普通缓存清理。
  /// 调用方应先 await pinnedPaths；未完成加载前也不授权清理旧目录。
  bool isProtected(String diskPath) {
    final available = _availableFilePath;
    if (available == null) return false;
    final candidate = _key(p.normalize(p.absolute(diskPath)));
    final index = _key(p.normalize(p.absolute(available)));
    if (candidate == index || candidate == '$index.part') return true;
    final directory = p.dirname(index);
    if ((_loadedFile != index || _cache == null || _unresolvedIndex) &&
        p.isWithin(directory, candidate)) {
      return true;
    }
    if (isPinned(diskPath)) return true;
    return candidate.endsWith('.json') &&
        (_cache ?? const <String>{}).any((path) =>
            p.withoutExtension(path) == p.withoutExtension(candidate));
  }

  /// 将 [diskPath] 加入 pin 表。
  Future<void> pin(String diskPath) async {
    final pinned = await _load();
    if (pinned.add(_key(diskPath))) await _flush();
  }

  /// 批量 pin，避免多次写盘。
  Future<void> pinAll(Iterable<String> diskPaths) async {
    final pinned = await _load();
    var changed = false;
    for (final path in diskPaths) {
      if (pinned.add(_key(path))) changed = true;
    }
    if (changed) await _flush();
  }

  /// 从 pin 表移除 [diskPath]。
  Future<void> unpin(String diskPath) async {
    final pinned = await _load();
    if (pinned.remove(_key(diskPath))) await _flush();
  }

  /// 批量 unpin。
  Future<void> unpinAll(Iterable<String> diskPaths) async {
    final pinned = await _load();
    var changed = false;
    for (final path in diskPaths) {
      if (pinned.remove(_key(path))) changed = true;
    }
    if (changed) await _flush();
  }

  /// 明确解除旧保护并删除旧索引；不删除图片，不影响现有作品关联。
  Future<void> clearAll() async {
    final file = File(_filePath);
    if (await file.exists()) await file.delete();
    final part = File('${file.path}.part');
    if (await part.exists()) await part.delete();
    _loadEpoch++;
    _loading = null;
    _cache = {};
    _loadedFile = _key(p.normalize(p.absolute(_filePath)));
    _unresolvedIndex = false;
  }

  /// 仅供测试：重置内存缓存，强制下次从磁盘重新读取。
  @visibleForTesting
  void resetCache() {
    _loadEpoch++;
    _loading = null;
    _cache = null;
    _loadedFile = null;
    _unresolvedIndex = false;
  }
}
