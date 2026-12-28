/// 下载根与系统相册之间的隔离层（080 P2）。
///
/// ## 产品语义
///
/// 下载内容是 App 自己的本地库，**默认不该进系统相册**。真机实证：迁移到
/// 公共存储（`/storage/emulated/0/...`）后，MediaStore 把新目录当"新增文件"
/// 重新索引/生成缩略图，「相册」进程 500% CPU、「媒体」120%。
///
/// 手段只有两个，都在本文件里：
/// 1. 下载根放 `.nomedia`（MediaScanner 跳过整棵子树）；
/// 2. 用户显式允许相册可见时，删掉 `.nomedia` 并批量 `scanFile` 通知新路径。
///
/// ## 落点
///
/// `SharedPreferences` 键 [kDownloadRootMediaVisiblePrefsKey]，默认 `false`
/// （与 `download_migration_low_storage` 同款先例）。**不复用 settings[109]、
/// 不新增 settings 索引**（109 = 原 177 空占位，048 衍生「下载后自动刷新」计划的
/// 书面预留；18 计划槽位重排后仍是预留槽，取消前不得被其他功能占用）。
///
/// ## 失败处理
///
/// 所有文件操作与原生调用都**静默降级**：`.nomedia` 写不进去只是相册多扫一遍，
/// 原生通道缺失（iOS/桌面/旧包）只是不通知 MediaStore —— 都不能影响迁移本身。
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'download_directory_migration.dart' show kNoMediaFileName;
import 'log.dart';

/// 是否允许系统相册索引下载内容（`SharedPreferences` 键，默认 false）。
const String kDownloadRootMediaVisiblePrefsKey = 'download_root_media_visible';

/// 批量通知 MediaStore 的原生通道（080 P2-3）。
///
/// 方法：`scanFiles`（新增/刷新索引）、`forgetPaths`（删除旧根残留记录）。
/// 两侧都必须**静默降级**：通道不存在、权限不足、Android 14 限制都只返回 0。
const MethodChannel kMigrationMediaChannel =
    MethodChannel('shiki.picakeep/migration_media');

/// 一次批量扫描最多通知多少个文件。
///
/// 下载库可能有几万张图，一次全塞进通道会让主线程长时间排队；相册可见是
/// 用户主动开的低频操作，取前 [kMediaScanMaxFiles] 个足够让新内容出现在相册里，
/// 剩下的交给系统后续扫描。
const int kMediaScanMaxFiles = 500;

/// 会被通知给 MediaStore 的文件扩展名（小写、含点）。
const Set<String> kMediaFileExtensions = <String>{
  '.jpg',
  '.jpeg',
  '.png',
  '.gif',
  '.webp',
  '.bmp',
  '.heic',
  '.heif',
  '.mp4',
  '.webm',
  '.mkv',
};

/// 下载根的相册可见性控制器。
///
/// 单例，与 `DownloadMigrationController` 同款用法：UI/迁移流程读
/// [visible]，写 [setVisible]；迁移流程用 [applyRoot] 把开关落到具体根上。
class DownloadMediaVisibility extends ChangeNotifier {
  DownloadMediaVisibility._();

  static final DownloadMediaVisibility instance = DownloadMediaVisibility._();

  bool _visible = false;
  bool _loaded = false;

  /// `true` = 允许系统相册索引下载内容（`.nomedia` 不存在）。
  bool get visible => _visible;

  /// 是否已经从 `SharedPreferences` 读过（未读时 [visible] 是默认值 false）。
  bool get loaded => _loaded;

  /// 读取偏好。可重复调用；读不到按 `false`（安全侧：默认不进相册）。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _visible = prefs.getBool(kDownloadRootMediaVisiblePrefsKey) ?? false;
    } catch (_) {
      _visible = false;
    }
    _loaded = true;
    notifyListeners();
  }

  /// 设置开关并落盘；[roots] 非空时立即把新状态应用到这些根上。
  ///
  /// 返回**应用失败**的根（空列表 = 全部成功）。UI 据此弹提示，不再"静默
  /// 返回 false"（080 P2-2）。
  Future<List<String>> setVisible(
    bool value, {
    Iterable<String> roots = const <String>[],
  }) async {
    _visible = value;
    _loaded = true;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(kDownloadRootMediaVisiblePrefsKey, value);
    } catch (_) {
      // 存不下来只影响下次启动的默认值，不影响本次行为。
    }
    final failed = <String>[];
    for (final root in roots) {
      if (!await applyRoot(root)) {
        failed.add(root);
      }
    }
    return failed;
  }

  /// 按当前开关把 [root] 落到"可见/不可见"。
  Future<bool> applyRoot(String root) async {
    if (debugForceApplyRootFailure) {
      _warn('测试注入：相册可见性应用失败：${p.basename(root)}');
      return false;
    }
    return _visible ? showRoot(root) : hideRoot(root);
  }

  /// [root] 下当前是否有 `.nomedia`（只读；UI 用它复查开关是否真的生效）。
  Future<bool> isHidden(String root) async {
    final path = root.trim();
    if (path.isEmpty) return false;
    try {
      return await _markerFile(path).exists();
    } catch (_) {
      return false;
    }
  }

  /// 确保 [root] 目录存在（迁移**复制前**写 `.nomedia` 用）。
  ///
  /// 首次迁移时目标根还不存在，`hideRoot` 会直接跳过 —— 那样标记就写晚了，
  /// 复制期间目标根仍会被 MediaStore 扫。这里先建目录，失败返回 false。
  Future<bool> ensureRoot(String root) async {
    final path = root.trim();
    if (path.isEmpty || !p.isAbsolute(path)) return false;
    try {
      final dir = Directory(path);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return await dir.exists();
    } catch (e) {
      _warn('创建下载根失败：${p.basename(path)}（$e）');
      return false;
    }
  }

  /// 最近一次失败的原因（`null` = 没有失败）。
  ///
  /// 080 复查 should 1：`.nomedia` / MediaStore 的失败不能只是"静默返回 false"，
  /// 至少要让 UI/日志能说一句"相册隔离没生效"。
  String? get lastWarning => _lastWarning;
  String? _lastWarning;

  /// 确保 [root] 下有 `.nomedia`。
  ///
  /// 返回"最终 `.nomedia` 是否存在"。写不进去（权限/只读）返回 false，
  /// **不抛** —— 调用方（迁移）不能因为一个标记文件失败。
  ///
  /// ## 这里**只写标记**，绝不删索引（088 收官修复）
  ///
  /// 旧实现写完标记还会 `await forgetRoot(root)`。那是把"别让相册索引"做成了
  /// "把已经索引的行删掉"，而 `contentResolver.delete` 在共享存储上删行时
  /// **可能连物理文件一起删**。更致命的是调用时机：`DownloadMigrationController`
  /// 在**迁移开始前**就对本函数传目标根——那一刻目标根是空的、或刚刚 seed 完
  /// （里面只有 `download.db` 和即将复制的条目），正是最不能动它的时候。
  /// 真机事故就是这条路径把刚 seed 的 `to/download.db` 删没的。
  ///
  /// 目标根要的只是"相册不要索引"：`.nomedia` 就够了。已经索引过的旧行由
  /// 用户显式关闭开关时承担（见 [setVisible]），源根的残留行由迁移完成后的
  /// [forgetRoot] 承担，两者都与"正在建的目标根"无关。
  Future<bool> hideRoot(String root) async {
    final path = root.trim();
    if (path.isEmpty) return false;
    try {
      if (!p.isAbsolute(path)) return false;
      if (!await _directoryExists(path)) return false;
      final marker = _markerFile(path);
      if (!await marker.exists()) {
        await marker.writeAsString('', flush: false);
      }
      if (!await marker.exists()) {
        _warn('无法写入 .nomedia：${p.basename(path)}');
        return false;
      }
    } catch (e) {
      _warn('写入 .nomedia 失败：${p.basename(path)}（$e）');
      return false;
    }
    return true;
  }

  /// 删除 `.nomedia` 并批量通知 MediaStore（仅"允许相册"时调用）。
  ///
  /// 返回"最终 `.nomedia` 是否已不存在"。删不掉（R3）返回 false，调用方应保留
  /// 提示，不能假装成功。
  Future<bool> showRoot(String root) async {
    final path = root.trim();
    if (path.isEmpty) return false;
    // 080 复查 should 4：目录不存在时没有"可显示"的根，不能返回 true。
    if (!await _directoryExists(path)) {
      _warn('目录不存在，无法显示：${p.basename(path)}');
      return false;
    }
    try {
      final marker = _markerFile(path);
      if (await marker.exists()) {
        await marker.delete();
      }
      if (await marker.exists()) {
        _warn('无法删除 .nomedia：${p.basename(path)}');
        return false;
      }
    } catch (e) {
      _warn('删除 .nomedia 失败：${p.basename(path)}（$e）');
      return false;
    }
    // 删掉隔离标记后必须主动通知：`.nomedia` 只能挡住**后续**扫描，已经索引过
    // 的旧记录（R4）要靠这次批量 scanFile 才会重新出现。
    await scanRoot(path);
    return true;
  }

  /// 撤掉 [root] 下的 `.nomedia`，**不通知 MediaStore**。
  ///
  /// 只服务「复制到本应用」的失败回滚：复制没完成时目标不是可用的下载根，
  /// 留着复制前的标记会得到「只剩一个标记、内容为空」的假完成状态。
  ///
  /// 不能复用 [showRoot]：那条路删完标记会 `scanRoot`，等于把半成品副本
  /// **主动送进**相册索引 —— 与回滚的意图正相反。
  Future<bool> removeRootMarker(String root) async {
    final path = root.trim();
    if (path.isEmpty || !p.isAbsolute(path)) return false;
    try {
      final marker = _markerFile(path);
      if (await marker.exists()) {
        await marker.delete();
      }
      return !await marker.exists();
    } catch (e) {
      _warn('删除 .nomedia 失败：${p.basename(path)}（$e）');
      return false;
    }
  }

  /// 递归收集 [root] 下的媒体文件并批量通知（最多 [kMediaScanMaxFiles] 个）。
  Future<int> scanRoot(String root) async {
    final files = await _collectMediaFiles(root);
    if (files.isEmpty) return 0;
    return scanPaths(files);
  }

  /// 批量通知 MediaStore：这些路径是媒体文件。
  ///
  /// 通道缺失/抛错一律返回 0（静默降级，不影响迁移）。
  Future<int> scanPaths(Iterable<String> paths) async {
    final list = paths
        .map((path) => path.trim())
        .where((path) => path.isNotEmpty)
        .take(kMediaScanMaxFiles)
        .toList(growable: false);
    if (list.isEmpty) return 0;
    try {
      final scanned = await kMigrationMediaChannel
          .invokeMethod<int>('scanFiles', <String, Object?>{'paths': list});
      return scanned ?? 0;
    } catch (e) {
      _warn('通知相册索引失败：$e');
      return 0;
    }
  }

  /// 通知 MediaStore 忘掉 [root] 下**已经在磁盘上不存在**的记录。
  ///
  /// 080 复查 must-fix 3：**迁移完成即调用**，不再要求"目录不存在"。
  /// 旧实现要求目录消失，但迁移只删源**条目**、源根目录本身永远保留 →
  /// `forgetPaths` 在生产路径上永远不会执行。
  ///
  /// ## 调用契约（088 收官修复）
  ///
  /// **只允许在源根内容确认已经不在之后调用**（`sourceSettled` 为真时）。
  /// 删一行 MediaStore 记录不只是"从相册里拿掉一个条目"，在共享存储上连物理
  /// 文件都可能一起没；所以"文件还在"的时候调它就是在删用户数据。
  ///
  /// 第二道保险在原生侧：`MigrationMediaScanner.forgetPaths` 会先按
  /// `File(_data).exists()` 过滤，只删"文件确实已经不在了"的残留行。即使这里
  /// 误调，也只会清没人认领的孤儿行，碰不到真实文件。
  ///
  /// 本函数**不再**被 [hideRoot] 调用：目标根在迁移开始时还没建好内容，
  /// 那个时机调它等于冲着"刚 seed 完的 `to/download.db`"下手。
  Future<int> forgetRoot(String root) async {
    final path = root.trim();
    if (path.isEmpty) return 0;
    try {
      final removed = await kMigrationMediaChannel.invokeMethod<int>(
          'forgetPaths', <String, Object?>{'paths': <String>[path]});
      return removed ?? 0;
    } catch (e) {
      _warn('清理相册旧记录失败：${p.basename(path)}（$e）');
      return 0;
    }
  }

  void _warn(String message) {
    _lastWarning = message;
    LogManager.addLog(LogLevel.warning, 'DownloadMediaVisibility', message);
    notifyListeners();
  }

  File _markerFile(String root) => File(p.join(root, kNoMediaFileName));

  Future<bool> _directoryExists(String path) async {
    try {
      return await Directory(path).exists();
    } catch (_) {
      return false;
    }
  }

  Future<List<String>> _collectMediaFiles(String root) async {
    final result = <String>[];
    try {
      if (!await _directoryExists(root)) return result;
      await for (final entity
          in Directory(root).list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path).toLowerCase();
        if (!kMediaFileExtensions.any(name.endsWith)) continue;
        result.add(entity.path);
        if (result.length >= kMediaScanMaxFiles) break;
      }
    } catch (_) {
      // 读不动就按"能收多少算多少"。
    }
    return result;
  }
}

/// 测试注入：为 true 时 [DownloadMediaVisibility.applyRoot] 一律失败。
///
/// 用来覆盖"开关点了但没生效 → SnackBar 提示"的 UI 路径；生产代码永远不写它。
@visibleForTesting
bool debugForceApplyRootFailure = false;

/// 测试用：把单例恢复成"未加载 + 默认不可见"。
///
/// 单例状态会跨用例泄漏（`visible=true` 会让下一个用例的迁移不写 `.nomedia`），
/// 所以每个用例开头都要调它。
@visibleForTesting
void debugResetDownloadMediaVisibility() {
  debugForceApplyRootFailure = false;
  DownloadMediaVisibility.instance
    .._visible = false
    .._loaded = false;
}
