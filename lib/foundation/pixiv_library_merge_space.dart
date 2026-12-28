/// Pixiv 下载根合并：空间估算与只读可用空间探测（计划 §5.6，P0）。
///
/// 单位统一 **bytes**，整数。
///
/// 所需字节的唯一口径由 A 的纯函数提供（models）：
/// `moveBytes + max(64 MiB, ceil(moveBytes * 5%))`，即
/// `pixivMergeEstimatedRequiredBytes(moveBytes)` /
/// `pixivMergeSafetyMarginBytes(moveBytes)`；本文件只接收已算好的
/// `estimatedRequired` 作为唯一比较基准，**不会**再对结果追加余量或算第二次。
/// moveBytes 只含最终 `move` 项的真实复制字节（duplicate/conflict/
/// unprocessed 不计）。`moveBytes=0` 仍有 64 MiB 固定余量。
///
/// 可写性边界：
/// - 本文件**只读、不创建目录、不写探针、不修改任何文件**；
/// - 仅 Android/Linux 尝试 `df -k <单个绝对路径>`（参数数组直传，不经 shell）；
///   Windows/其它平台、命令缺失、解析失败、探针抛错 → 可用空间未知（-1），
///   **不算充足，也不作为根级阻塞**：只给 warning，由写入期 ENOSPC 安全失败；
/// - 测试可注入 [probe]（返回该路径所在卷可用字节，负数/异常=未知），不会跑真实
///   `df`/不写盘。探针拿到的路径是 targetRoot 或它最近存在的祖先（与计划一致）。
library;

import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

/// [MergeSpaceEstimate.availableBytes] 的未知哨兵。
const int kPixivMergeSpaceAvailableUnknown = -1;

/// 空间探测注入：返回 `probePath` 所在卷可用 **bytes**；<0 或抛错表示未知。
typedef PixivMergeSpaceProbe = FutureOr<int> Function(String probePath);

enum MergeSpaceStatus {
  /// 已知可用字节 >= 需要字节。
  sufficient,

  /// 已知可用字节 < 需要字节 → 预检应阻塞/拒绝。
  insufficient,

  /// 查不到（Windows/探针失败/命令失败）→ 只警告、不阻塞；不把未知当充足。
  unknown,
}

/// [estimatePixivMergeSpace] 的结果。字段全是 bytes（[availableBytes] 例外用
/// -1 表示未知）。不变量：
/// - `unknown == true` ⇔ `availableBytes < 0` ⇔ `sufficient == null`；
/// - `sufficient == false` ⇔ 已知且不足（`status == insufficient`），此时
///   `warning != null` 且预检可据 [blocksMerge] 拒绝；
/// - `sufficient == true` ⇔ `status == sufficient`，`warning == null`。
class MergeSpaceEstimate {
  const MergeSpaceEstimate({
    required this.requiredBytes,
    required this.availableBytes,
    required this.sufficient,
    required this.unknown,
    this.warning,
    this.probedPath,
  });

  /// 与 [estimatePixivMergeSpace] 的 `estimatedRequired` 相同（bytes）。
  final int requiredBytes;

  /// 目标卷可用字节；未知为 [kPixivMergeSpaceAvailableUnknown]（-1）。
  final int availableBytes;

  /// 已知时：`availableBytes >= requiredBytes`；未知为 null（不是 false/true）。
  final bool? sufficient;

  /// 是否未知（等价于 `availableBytes < 0`）。未知不是充足。
  final bool unknown;

  /// 未知/不足时的中文提示；充足为 null。
  final String? warning;

  /// 实际传给探针的路径（targetRoot 或最近存在祖先；未知/未探测时为 null）。
  final String? probedPath;

  /// `estimatedRequired` 的同义别名（计划字段名）。
  int get estimatedRequired => requiredBytes;
  bool get isKnown => !unknown;
  bool get isSufficient => sufficient == true;
  bool get isInsufficient => sufficient == false;

  /// 已知不足应阻塞合并；未知/充足不阻塞（未知只警告）。
  bool get blocksMerge => sufficient == false;

  MergeSpaceStatus get status {
    if (unknown) return MergeSpaceStatus.unknown;
    return sufficient == true
        ? MergeSpaceStatus.sufficient
        : MergeSpaceStatus.insufficient;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'requiredBytes': requiredBytes,
        'availableBytes': availableBytes,
        'sufficient': sufficient,
        'unknown': unknown,
        'warning': warning,
        'probedPath': probedPath,
      };
}

/// 估算 `estimatedRequired` 字节是否可写入 [targetRoot] 所在卷。
///
/// 调用方应先用 A 的
/// `pixivMergeEstimatedRequiredBytes(moveBytes)` 得到 `estimatedRequired`
/// （`moveBytes + max(64 MiB, ceil(moveBytes*5%))`，只算一次），再传进来。
///
/// [probe] 省略时：仅 Android/Linux 尝试 `df -k`（Android 先试绝对路径
/// `/system/bin/df`，再用 PATH 的 `df`），其它平台不执行外部命令，返回未知。
/// 注入 probe 时任何平台都会调用它（只传一个已存在路径，绝不写盘）。
///
/// 已知不足 → `sufficient == false`（预检阻塞）；未知 → `sufficient == null,
/// unknown == true`（warning，不阻塞，交给写入期 ENOSPC 安全失败）。
Future<MergeSpaceEstimate> estimatePixivMergeSpace(
  int estimatedRequired,
  String targetRoot, {
  PixivMergeSpaceProbe? probe,
}) async {
  if (estimatedRequired < 0) {
    throw ArgumentError.value(estimatedRequired, 'estimatedRequired', '不能为负数');
  }
  String? probePath;
  if (targetRoot.trim().isNotEmpty) {
    try {
      probePath = _nearestExistingPath(targetRoot);
    } catch (_) {
      probePath = null;
    }
  }
  var available = kPixivMergeSpaceAvailableUnknown;
  if (probePath != null) {
    try {
      final int? probed;
      if (probe != null) {
        probed = await probe(probePath);
      } else if (Platform.isAndroid || Platform.isLinux) {
        probed = await _defaultDfAvailableBytes(probePath);
      } else {
        probed = null;
      }
      if (probed != null && probed >= 0) available = probed;
    } catch (_) {
      available = kPixivMergeSpaceAvailableUnknown;
    }
  }

  if (available < 0) {
    return MergeSpaceEstimate(
      requiredBytes: estimatedRequired,
      availableBytes: kPixivMergeSpaceAvailableUnknown,
      sufficient: null,
      unknown: true,
      warning: '无法查询目标卷可用空间，请自行确认是否足够：'
          '需要约 ${_formatBytes(estimatedRequired)}。'
          '未知不作为“充足”，写入期空间不足会安全失败（不覆盖/不删除已有数据）。',
      probedPath: probePath,
    );
  }
  if (available < estimatedRequired) {
    return MergeSpaceEstimate(
      requiredBytes: estimatedRequired,
      availableBytes: available,
      sufficient: false,
      unknown: false,
      warning: '目标卷可用空间不足：需要 ${_formatBytes(estimatedRequired)}，'
          '可用 ${_formatBytes(available)}。请清理目标卷空间后重试。',
      probedPath: probePath,
    );
  }
  return MergeSpaceEstimate(
    requiredBytes: estimatedRequired,
    availableBytes: available,
    sufficient: true,
    unknown: false,
    probedPath: probePath,
  );
}

/// 解析 `df -k` 输出里的 Available（KiB→bytes）。失败返回 -1。
///
/// 与 `download_directory_migration.dart` 的解析口径一致：跳过表头，数据行按
/// 空白分列，第 4 列（index 3）是 1K-blocks 单位的 Available。支持 Windows
/// CRLF；任一行列数不足/不是非负整数则跳过该行，没有合法数据行 → -1。
int parsePixivMergeDfAvailableBytes(String output) {
  final lines = output
      .split(RegExp(r'[\r\n]+'))
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  if (lines.length < 2) return kPixivMergeSpaceAvailableUnknown;
  for (var i = 1; i < lines.length; i++) {
    final parts = lines[i].split(RegExp(r'\s+'));
    if (parts.length < 4) continue;
    final availableKib = int.tryParse(parts[3]);
    if (availableKib == null || availableKib < 0) continue;
    return availableKib * 1024;
  }
  return kPixivMergeSpaceAvailableUnknown;
}

/// 目标路径最近存在的祖先（targetRoot 存在就是它自己）；不存在返回 null。
/// 只做 `typeSync(followLinks:false)` 存在性判断，不创建目录、不改写路径。
String? _nearestExistingPath(String path) {
  var current = p.normalize(p.absolute(path));
  while (true) {
    try {
      if (FileSystemEntity.typeSync(current, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return current;
      }
    } catch (_) {
      // 继续向上找，全部不可访问/到根则未知。
    }
    final parent = p.dirname(current);
    if (parent == current) return null;
    current = parent;
  }
}

Future<int> _defaultDfAvailableBytes(String path) async {
  if (Platform.isAndroid) {
    final absolute = await _runDf('/system/bin/df', path);
    if (absolute >= 0) return absolute;
  }
  return _runDf('df', path);
}

Future<int> _runDf(String executable, String path) async {
  try {
    // 参数数组直传：path 是单个参数，不经 shell，无注入/重定向；df 只读。
    final result = await Process.run(executable, <String>['-k', path]);
    if (result.exitCode != 0) return kPixivMergeSpaceAvailableUnknown;
    final stdout = result.stdout;
    final text = stdout is String ? stdout : stdout.toString();
    return parsePixivMergeDfAvailableBytes(text);
  } catch (_) {
    return kPixivMergeSpaceAvailableUnknown;
  }
}

String _formatBytes(int bytes) {
  final mib = bytes / (1024 * 1024);
  final fixed = mib >= 100
      ? mib.toStringAsFixed(0)
      : (mib >= 1 ? mib.toStringAsFixed(1) : mib.toStringAsFixed(2));
  return '$fixed MiB（$bytes bytes）';
}
