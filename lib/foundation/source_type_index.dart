// 「type 哈希 → 源标识」的持久化反向索引。
//
// ## 为什么需要这张表（type 不可逆）
//
// 收藏/历史落库的 `type` 是 `'custom_<源key>'.hashCode` 或
// `'custom_js_<源key>'.hashCode` —— **哈希不可逆**：拿到一个
// `823512256` 这样的 int，永远算不回它原来是 `wnacg` 还是别的 key。
//
// 现有唯一的动态反查路径是
// `ComicSourceTypeRegistry._jsSourceKeyFromInstalledSources`：它只遍历
// **已安装**的 JS 源。源一卸载，反查就永久失败 —— 显示名退化成裸数字
// （用户实际看到过 `823512256`），打开逻辑也拿不到「该降级到哪个源」。
//
// 这张表在**还能拿到 key 与显示名的时候**（venera 包导入时，包内带 `.js`，
// 与源是否安装无关）把「哪个 type 属于哪个源、这个源叫什么」写成数据存下来；
// 之后不管源装没装、应用重启多少次，都能反查出源标识与显示名。
//
// ## 为什么是独立 JSON 文件而不是 settings 槽位
//
// settings 有 231 槽位上限与严格的登记制度，而本表条目数随源数量增长、内容由
// 导入的数据决定 —— 这是「数据」不是「配置」。独立文件也便于整体 `clear()`。
//
// ## 生命周期
// - 写入：venera 包导入结束时批量写一次（导入服务先收集，避免逐条 IO）；
// - 读取：`ComicSourceTypeRegistry` 的最后一级兜底（内置表 → 历史别名 →
//   已装源反查 → 本索引）；
// - 清理：**卸载源时不删**记录（历史/收藏行还要靠它显示名字与降级）；
//   只有用户清除数据时才整体 [SourceTypeIndex.clear]。
//
// ## 容错与并发
//
// - 文件不存在 / 为空 / JSON 损坏 / 单条记录字段坏 → 当作「这部分没有记录」
//   并记日志，**绝不抛异常中断启动**（与 `JsSourceStore.readJson` 同口径）。
// - 写操作串行化并原子落盘（先写 `.tmp` 再 rename）：`recordAll` 是
//   「读-合并-写」，并发写会互相覆盖丢记录。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';

/// 一条 `type` → 源的反向索引记录。
///
/// 是**值对象**：相同内容即相等，方便 [SourceTypeIndex.recordAll] 判断
/// 「这条已经在表里了」而跳过无意义的落盘。
class SourceTypeRecord {
  const SourceTypeRecord({
    required this.sourceKey,
    required this.displayName,
    this.isBuiltIn = false,
  });

  /// 归一后的裸源 key（`wnacg` / `jm` / `copy_manga`）。
  ///
  /// 调用方必须传**已归一**的 key（不带 `custom_` / `custom_js_` 前缀）：
  /// 归一化规则属于 `ComicSourceTypeRegistry.normalizeSourceKey`，本文件不重复
  /// 实现一份前缀表，避免两处字面量分叉。读取侧会再做一次防御性归一。
  final String sourceKey;

  /// 显示名（从包内 `.js` 的 `name` 字段提取，或导入时的已知名）。
  ///
  /// 提不到时调用方退化成 [sourceKey]：显示 `wnacg` 也比显示数字有用。
  final String displayName;

  /// 是否为内置源（内置源有固定枚举值，一般不需要写这张表，
  /// 但保留字段以便未来统一）。
  final bool isBuiltIn;

  /// 落盘形态：`{"key": "wnacg", "name": "紳士漫畫", "builtIn": false}`。
  Map<String, Object?> toJson() => <String, Object?>{
        'key': sourceKey,
        'name': displayName,
        'builtIn': isBuiltIn,
      };

  /// 从磁盘的一条记录解析；`key` 非法（缺失 / 空）返回 null，由调用方隔离该条。
  ///
  /// 其余字段缺省成空值：`name` 缺失退化成 key（比空串好用），`builtIn` 缺失
  /// 按 false 处理（历史里没有内置源记录）。
  static SourceTypeRecord? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final key = raw['key'];
    if (key is! String || key.trim().isEmpty) return null;
    final sourceKey = key.trim();
    final rawName = raw['name'];
    final name = rawName is String ? rawName.trim() : '';
    return SourceTypeRecord(
      sourceKey: sourceKey,
      displayName: name.isEmpty ? sourceKey : name,
      isBuiltIn: raw['builtIn'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SourceTypeRecord &&
      other.sourceKey == sourceKey &&
      other.displayName == displayName &&
      other.isBuiltIn == isBuiltIn;

  @override
  int get hashCode => Object.hash(sourceKey, displayName, isBuiltIn);

  @override
  String toString() =>
      'SourceTypeRecord($sourceKey, $displayName, builtIn: $isBuiltIn)';
}

/// 持久化的「type 哈希 → 源标识」反向索引。
///
/// 存储位置：`<App.dataPath>/source_type_index.json`（与立项的其它 appdata
/// JSON 同级，如 `library_trash.json` / `pixiv_root_move.json`）。
/// 格式：`{"<typeInt>": {"key": "wnacg", "name": "紳士漫畫", "builtIn": false}}`。
///
/// 全部方法都不抛异常：索引是展示与降级的辅助信息，坏掉最多让显示名退化成
/// 数字，绝不能把导入或启动拖垮。
abstract final class SourceTypeIndex {
  /// 索引文件名（位于数据目录根部）。
  static const String fileName = 'source_type_index.json';

  /// 日志标题（与 `Log.warning` 的 title 对齐）。
  static const String _logTitle = '源类型索引';

  /// 内存表；`null` 表示**还没加载**（区别于「已加载但是空表」）。
  ///
  /// 这个三态很重要：`App.dataPath` 在 `App.init` 之前不可读，此时若把空表当成
  /// 「已加载」，后面真正可读时就再也不会去读了。
  static Map<int, SourceTypeRecord>? _records;

  /// 进行中的异步加载（并发 `ensureLoaded` 只读一次盘）。
  static Future<void>? _loading;

  /// 测试专用数据目录覆盖；null 表示用 [App.dataPath]。
  static String? _directoryOverride;

  /// 写操作串行队列（读-合并-写，并发会互相覆盖丢记录）。
  static Future<void> _writeTail = Future<void>.value();

  /// 内容版本号：加载 / 写入 / 清空 / 测试重置时自增。
  ///
  /// `ComicSourceTypeRegistry` 用它判断「之前缓存的数字名可能已过期」并清缓存：
  /// 没有这个信号，索引加载完成后旧缓存里的数字名会一直显示到进程重启。
  static int _revision = 0;

  /// 内容版本号，见 [_revision]。
  static int get revision => _revision;

  /// 是否已经成功加载过（`false` 时 [lookup] 仍会尝试同步加载一次）。
  static bool get isLoaded => _records != null;

  /// 从磁盘加载（幂等，只加载一次）。
  ///
  /// 导入链路写索引前调用（保证在已有记录上合并，而不是覆盖整张表）；
  /// 渲染链路的同步 [lookup] 另有懒加载，见那里的说明。
  static Future<void> ensureLoaded() {
    if (_records != null) return Future<void>.value();
    final loading = _loading;
    if (loading != null) return loading;
    final future = _loadFromDisk().whenComplete(() => _loading = null);
    _loading = future;
    return future;
  }

  /// 查一条；没加载时先尝试同步加载。
  ///
  /// ## 为什么这里允许同步读盘
  ///
  /// [lookup] 由 `ComicSourceTypeRegistry.displayNameOf` 在**渲染帧**里同步调用
  /// （收藏/历史列表滚动时每帧几百次），没有 await 的余地。文件只有几十条记录，
  /// 一次同步读的代价远小于「首帧显示数字、之后还必须等一次重建才修正」。
  /// 加载完成后 `_records` 非空，后续调用是纯内存查表。
  ///
  /// `App.dataPath` 尚未就绪时直接返回 null（**不标记为已加载**），等初始化完成
  /// 后的下一次调用再读。
  static SourceTypeRecord? lookup(int type) {
    if (_records == null) {
      _loadSyncIfNeeded();
    }
    return _records?[type];
  }

  /// 批量写入并落盘（导入结束时调一次，避免逐条 IO）。
  ///
  /// 与磁盘上的已有记录**合并**（不是覆盖）：重复导入不同包时不能把先前登记的
  /// 源记录抹掉。写失败只记日志、不抛异常（导入不该因为一张辅助表失败）。
  ///
  /// 内容没有变化时不落盘：重复导入同一包不会产生无意义的磁盘写。
  static Future<void> recordAll(Map<int, SourceTypeRecord> records) {
    if (records.isEmpty) return Future<void>.value();
    return _serial(() async {
      await ensureLoaded();
      final current = _records;
      if (current == null) {
        // 数据目录还不可用：没有可安全合并的基线，宁可这次不写，也不覆盖磁盘
        // 上可能已有的记录。
        Log.warning(_logTitle, '数据目录未就绪，本次 ${records.length} 条记录未写入');
        return;
      }
      final merged = Map<int, SourceTypeRecord>.of(current);
      var changed = false;
      for (final entry in records.entries) {
        if (merged[entry.key] == entry.value) continue;
        merged[entry.key] = entry.value;
        changed = true;
      }
      if (!changed) return;
      _records = Map<int, SourceTypeRecord>.unmodifiable(merged);
      _revision++;
      await _writeToDisk(merged);
    });
  }

  /// 全部清空（用户清除数据时用）。
  ///
  /// 卸载单个源时**不要**调这个：历史/收藏行还在，删了显示名又会变回数字。
  static Future<void> clear() => _serial(() async {
        _records = const <int, SourceTypeRecord>{};
        _revision++;
        final directory = _resolveDirectory();
        if (directory == null) return;
        final file = File(p.join(directory, fileName));
        try {
          if (await file.exists()) await file.delete();
        } catch (error) {
          // 删不掉文件不影响「本次进程内已清空」，下次启动最多读到旧记录。
          Log.warning(_logTitle, '删除 $file 失败：$error');
        }
      });

  /// 仅测试用：设置（或清除）数据目录覆盖，并丢弃内存表。
  ///
  /// 传同一个目录再调一次，等价于「模拟应用重启」：内存清空，下次 lookup /
  /// ensureLoaded 重新从磁盘读。
  @visibleForTesting
  static void setDirectoryForTesting(String? directoryPath) {
    _directoryOverride = directoryPath;
    _records = null;
    _loading = null;
    _revision++;
  }

  /// 仅测试用：重置内存状态与测试覆盖（不动磁盘文件）。
  @visibleForTesting
  static void resetForTesting() {
    _directoryOverride = null;
    _records = null;
    _loading = null;
    _writeTail = Future<void>.value();
    _revision++;
  }

  // ---------------------------------------------------------------------------
  // 内部实现
  // ---------------------------------------------------------------------------

  /// 当前数据目录；`App.dataPath` 未就绪时返回 null。
  ///
  /// `App.dataPath` 是 `late final`，`App.init` 之前访问会抛
  /// `LateInitializationError`；这里捕获并返回 null（不记日志：这条路径在
  /// 启动早期可能每帧被走到，刷日志没有意义）。与
  /// `settings_layout_migration.dart` 的 `_dataPathOrNull` 同口径用宽 catch：
  /// 该 getter 只会抛「未初始化」这一种错，宽 catch 不会掩盖业务异常。
  static String? _resolveDirectory() {
    final override = _directoryOverride;
    if (override != null) return override;
    try {
      return App.dataPath;
    } catch (_) {
      return null;
    }
  }

  /// 同步懒加载：只在首次 [lookup] 时走一次盘。
  static void _loadSyncIfNeeded() {
    final directory = _resolveDirectory();
    if (directory == null) return;
    final file = File(p.join(directory, fileName));
    Map<int, SourceTypeRecord> records;
    try {
      records = _parse(
        file.existsSync() ? file.readAsStringSync() : '',
        '（同步读取）',
      );
    } catch (error) {
      // 读失败（权限/编码等）按空表处理：与损坏同口径，不能让渲染崩。
      Log.warning(_logTitle, '读取 $file 失败，按空表处理：$error');
      records = const <int, SourceTypeRecord>{};
    }
    _records = Map<int, SourceTypeRecord>.unmodifiable(records);
    _revision++;
  }

  /// 异步加载：`ensureLoaded` 用。
  static Future<void> _loadFromDisk() async {
    final directory = _resolveDirectory();
    if (directory == null) return;
    final file = File(p.join(directory, fileName));
    Map<int, SourceTypeRecord> records;
    try {
      records = _parse(
        await file.exists() ? await file.readAsString() : '',
        '',
      );
    } catch (error) {
      Log.warning(_logTitle, '读取 $file 失败，按空表处理：$error');
      records = const <int, SourceTypeRecord>{};
    }
    // 已经有内容（同步懒加载抢先完成）时不覆盖：两者读的是同一个文件，
    // 但同步那份可能已经被并发的 recordAll 更新过。
    if (_records == null) {
      _records = Map<int, SourceTypeRecord>.unmodifiable(records);
      _revision++;
    }
  }

  /// 解析索引文件内容；不存在 / 空 / 损坏 / 单条坏都降级，绝不抛异常。
  static Map<int, SourceTypeRecord> _parse(
    String text,
    String sourceLabel,
  ) {
    if (text.trim().isEmpty) return const <int, SourceTypeRecord>{};
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (error) {
      Log.warning(_logTitle, 'JSON 损坏$sourceLabel，按空表处理：$error');
      return const <int, SourceTypeRecord>{};
    }
    if (decoded is! Map) {
      Log.warning(_logTitle, '顶层不是对象$sourceLabel，按空表处理');
      return const <int, SourceTypeRecord>{};
    }
    final records = <int, SourceTypeRecord>{};
    var invalid = 0;
    for (final entry in decoded.entries) {
      final type = int.tryParse('${entry.key}');
      final record =
          type == null ? null : SourceTypeRecord.tryParse(entry.value);
      if (type == null || record == null) {
        invalid++;
        continue;
      }
      records[type] = record;
    }
    if (invalid > 0) {
      Log.warning(_logTitle, '隔离 $invalid 条无效记录（其余 ${records.length} 条可用）');
    }
    return records;
  }

  /// 原子写：同目录先写 `<path>.tmp`（flush 落盘）再 rename 覆盖。
  ///
  /// 中途被杀最多留下 `.tmp`，目标文件保持旧内容，不会出现半截 JSON。
  /// 写失败只记日志：调用方（导入）不该因为索引写失败而回滚用户数据。
  static Future<void> _writeToDisk(Map<int, SourceTypeRecord> records) async {
    final directory = _resolveDirectory();
    if (directory == null) {
      Log.warning(_logTitle, '数据目录未就绪，${records.length} 条记录未落盘');
      return;
    }
    final file = File(p.join(directory, fileName));
    try {
      await file.parent.create(recursive: true);
      final payload = <String, Object?>{
        for (final type in records.keys.toList()..sort())
          '$type': records[type]!.toJson(),
      };
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(jsonEncode(payload), flush: true);
      await temp.rename(file.path);
    } catch (error) {
      Log.warning(_logTitle, '写入 $file 失败：$error');
    }
  }

  /// 串行队列：把 [action] 排在上一次写之后，避免并发读-改-写丢记录。
  static Future<T> _serial<T>(Future<T> Function() action) {
    final result = _writeTail.then((_) => action());
    _writeTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return result;
  }
}
