part of 'settings_page.dart';

/// Android 主共享存储卷根目录。
///
/// 等价于 `Environment.getExternalStorageDirectory()`。普通应用在 Android 10
/// 及以下只有拿到这里的读写权限才真正能列目录、写文件；`/storage/emulated`
/// 只是它的挂载父目录（只给 traverse，不给 readdir），所以不能当浏览根。
const String kAndroidDefaultSharedStorageRoot = '/storage/emulated/0';

/// 目录读取错误卡按浏览模式区分的授权引导。
///
/// 公开它而不是复用私有的 `_AndroidDirectoryBrowseMode`，是为了让错误卡能被
/// 单元测试单独渲染，不必构造整个浏览页状态。
enum DirectoryReadErrorMode { normal, shizuku, root }

/// 打开内置目录浏览器的用途。
///
/// - [downloadDestination]：下载目的地，必须是**真实可写**的共享存储；Root /
///   Shizuku 的只读能力不能替代写权限。
/// - [readOnlySource]：只作为扫描/复制来源，不要求可写；Root / Shizuku 即可满足。
/// - [pickFile]：选一个**文件**（如 `.picadata` 导入包），返回**文件路径**。
///   只读能力即可：门禁强度与 [readOnlySource] 相同，Root / Shizuku 的只读通道
///   同样放行；点文件只“选中”，底部确认按钮才返回，目录仍可逐层进入。
enum DirectoryBrowserPurpose { downloadDestination, readOnlySource, pickFile }

/// 该用途是否只需要读权限。
///
/// 只有 [DirectoryBrowserPurpose.downloadDestination] 要求真实可写；其余用途
/// （含 [DirectoryBrowserPurpose.pickFile]）都按只读处理 —— 门禁可被 Root /
/// Shizuku 只读通道放行，也不做写探针。**新增用途必须在这里显式归类**，
/// 否则会被默认当成写用途而强制申请“所有文件访问权限”。
bool isReadOnlyDirectoryBrowserPurpose(DirectoryBrowserPurpose purpose) =>
    purpose != DirectoryBrowserPurpose.downloadDestination;

/// 文件名是否命中扩展名过滤。
///
/// - `fileExtensions` 为 `null` 或空 = 不过滤（任何文件都匹配）；
/// - 扩展名可带前导点（`.picadata`）也可不带，大小写不敏感；
/// - 只做**后缀**匹配，`xpicadata` / `picadata.zip` 都不算命中。
///
/// 放在 UI 层调用：三种权限来源（manageAllFiles / shizuku / root）的目录列表
/// 最终都汇成 `_DirectoryBrowserEntry`，在这里统一过滤才不会漏掉某个来源。
bool directoryBrowserFileMatchesExtensions(
  String fileName,
  List<String>? fileExtensions,
) {
  if (fileExtensions == null || fileExtensions.isEmpty) {
    return true;
  }
  final name = fileName.trim().toLowerCase();
  if (name.isEmpty) {
    return false;
  }
  for (final raw in fileExtensions) {
    var ext = raw.trim().toLowerCase();
    while (ext.startsWith('.')) {
      ext = ext.substring(1);
    }
    if (ext.isEmpty) {
      continue;
    }
    // 必须比 `.<ext>` 更长：`'.picadata'` 这种“只有扩展名”的隐藏文件没有
    // 主名，不当作可导入的包。
    final suffix = '.$ext';
    if (name.length > suffix.length && name.endsWith(suffix)) {
      return true;
    }
  }
  return false;
}

/// 目录浏览权限门禁结果。
enum DirectoryBrowsePermissionGate {
  allowed,
  needsLegacyPermission,
  needsAllFilesPermission,
  blockedLegacyNotActive,
  blockedUnavailable,
}

enum _AndroidDirectoryBrowseMode {
  manageAllFiles,
  shizuku,
  root,
}

class _DirectoryQuickPath {
  const _DirectoryQuickPath({
    required this.label,
    required this.path,
    this.browseMode,
  });

  final String label;
  final String path;
  final _AndroidDirectoryBrowseMode? browseMode;
}

class _DirectoryBrowserEntry {
  const _DirectoryBrowserEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
  });

  final String name;
  final String path;
  final bool isDirectory;
}

String _joinDirectoryPath(String parent, String child) {
  if (parent.isEmpty || parent == '/') {
    return '/$child';
  }
  if (parent.endsWith('/')) {
    return '$parent$child';
  }
  return '$parent/$child';
}

String? _parentDirectoryPath(String path) {
  final normalized = path.trim();
  if (normalized.isEmpty || normalized == '/') {
    return null;
  }
  final segments = normalized.split('/')..removeWhere((e) => e.isEmpty);
  if (segments.isEmpty) {
    return '/';
  }
  segments.removeLast();
  if (segments.isEmpty) {
    return '/';
  }
  return '/${segments.join('/')}';
}

String _normalizeDirectoryPath(String path) {
  final rawPath = path.trim().replaceAll('\\', '/');
  if (rawPath.isEmpty) {
    return '/';
  }
  var normalized = rawPath.startsWith('/') ? rawPath : '/$rawPath';
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized.isEmpty ? '/' : normalized;
}

/// 挂载父目录/别名：普通应用在这些路径上只能 traverse，不能 readdir。
///
/// 顺序按**最长前缀优先**排列：`/storage/self/primary` 必须先于
/// `/storage/self`，否则会被映射成 `<root>/primary`。
const List<String> _sharedStorageMountAliases = <String>[
  '/storage/self/primary',
  '/storage/self',
  '/mnt/user/0/primary',
  '/mnt/sdcard',
  '/sdcard',
];

bool _isSameOrChildPath(String path, String parent) {
  if (path.isEmpty || parent.isEmpty) {
    return false;
  }
  if (path == parent) {
    return true;
  }
  final normalizedParent =
      parent.endsWith('/') ? parent.substring(0, parent.length - 1) : parent;
  return path.startsWith('$normalizedParent/');
}

String? _sanitizedPrivateRoot(String? appPrivateRoot) {
  if (appPrivateRoot == null) {
    return null;
  }
  final sanitized = sanitizeDirectoryBrowserPath(appPrivateRoot);
  return sanitized.isEmpty ? null : sanitized;
}

/// 纯路径清洗：trim、反斜杠转 `/`、补前导 `/`、去尾 `/`、折叠 `.`/`..`。
///
/// **不做任何根映射**（`/storage/emulated` 会原样保留），空串/纯空白返回
/// `''` —— 下载目录里空串是合法语义（应用内默认目录），不能被规范化成 `/`。
/// 是否允许越过共享存储根由 [clampDirectoryBrowserPathForMode] 决定。
String sanitizeDirectoryBrowserPath(String path) {
  final rawPath = path.trim().replaceAll('\\', '/');
  if (rawPath.isEmpty) {
    return '';
  }
  final segments = <String>[];
  for (final segment in rawPath.split('/')) {
    if (segment.isEmpty || segment == '.') {
      continue;
    }
    if (segment == '..') {
      if (segments.isNotEmpty) {
        segments.removeLast();
      }
      continue;
    }
    segments.add(segment);
  }
  if (segments.isEmpty) {
    return '/';
  }
  return '/${segments.join('/')}';
}

/// 是否恰好是共享存储的挂载父目录/别名（不含其子路径）。
bool isSharedStorageMountAlias(String path) {
  final sanitized = sanitizeDirectoryBrowserPath(path);
  if (sanitized.isEmpty) {
    return false;
  }
  if (sanitized == '/' ||
      sanitized == '/storage' ||
      sanitized == '/storage/emulated') {
    return true;
  }
  return _sharedStorageMountAliases.contains(sanitized);
}

/// 把挂载别名映射到真实共享存储根。
///
/// 返回 `null` 表示无需映射。输入应当是**已 sanitize** 的路径；函数内部会再
/// sanitize 一次（幂等），避免调用方忘记先折叠 `.`/`..` 时把
/// `/storage/emulated/0/..` 当成挂载父目录保存下来。
String? mapSharedStorageMountAlias(
  String path, {
  String root = kAndroidDefaultSharedStorageRoot,
}) {
  final sanitized = sanitizeDirectoryBrowserPath(path);
  if (sanitized.isEmpty) {
    return null;
  }
  if (sanitized == '/' ||
      sanitized == '/storage' ||
      sanitized == '/storage/emulated') {
    return root;
  }
  for (final alias in _sharedStorageMountAliases) {
    if (sanitized == alias) {
      return root;
    }
    if (sanitized.startsWith('$alias/')) {
      return '$root${sanitized.substring(alias.length)}';
    }
  }
  const emulatedPrefix = '/storage/emulated/';
  if (sanitized.startsWith(emulatedPrefix)) {
    final rest = sanitized.substring(emulatedPrefix.length);
    if (rest.isNotEmpty && rest != '0' && !rest.startsWith('0/')) {
      return '$root/$rest';
    }
  }
  return null;
}

/// 是否是普通应用可直接访问的共享存储卷路径。
///
/// 只认主卷 `/storage/emulated/0` 与二级卷 `/storage/<volumeId>`；
/// `/storage/emulated`、`/storage/self` 这类挂载父目录不算。
bool isSharedStorageVolumePath(String path) {
  final sanitized = sanitizeDirectoryBrowserPath(path);
  if (sanitized.isEmpty) {
    return false;
  }
  const primaryRoot = '/storage/emulated/0';
  if (sanitized == primaryRoot || sanitized.startsWith('$primaryRoot/')) {
    return true;
  }
  const storagePrefix = '/storage/';
  if (!sanitized.startsWith(storagePrefix)) {
    return false;
  }
  final rest = sanitized.substring(storagePrefix.length);
  if (rest.isEmpty) {
    return false;
  }
  final volumeId = rest.split('/').first;
  if (volumeId.isEmpty || volumeId == 'emulated' || volumeId == 'self') {
    return false;
  }
  return true;
}

/// 当前路径是否应优先采用用户显式选择的 Root/Shizuku 模式。
///
/// 只对特权路径（`/data*`、`Android/data*`）与挂载别名成立。普通共享卷
/// `/storage/emulated/0`、`/storage/<volumeId>` 即使设备有 Root/Shizuku 也
/// 优先走 `manageAllFiles`，否则普通下载目录会被自动抢成 Root 模式。
bool shouldHonorPreferredPrivilegedMode(String path) {
  final sanitized = sanitizeDirectoryBrowserPath(path);
  if (sanitized.isEmpty) {
    return false;
  }
  return _requiresPrivilegedDirectoryAccess(sanitized) ||
      isSharedStorageMountAlias(sanitized);
}

/// 按浏览模式把路径钳制到该模式实际可访问的范围。
///
/// 固定顺序：sanitize（折叠 `.`/`..`）→ 空串回根 → 特权模式原样返回 →
/// 挂载别名映射 → 本应用私有目录例外 → 特权路径回根 → 非共享卷回根。
/// **不能先映射后折叠**：`/storage/emulated/0/..` 会因此变成挂载父目录。
String clampDirectoryBrowserPathForMode(
  String path, {
  required bool allowAboveSharedRoot,
  String root = kAndroidDefaultSharedStorageRoot,
  String? appPrivateRoot,
}) {
  final sanitized = sanitizeDirectoryBrowserPath(path);
  if (sanitized.isEmpty) {
    return root;
  }
  if (allowAboveSharedRoot) {
    return sanitized;
  }
  final mapped = mapSharedStorageMountAlias(sanitized, root: root) ?? sanitized;
  final privateRoot = _sanitizedPrivateRoot(appPrivateRoot);
  if (privateRoot != null && _isSameOrChildPath(sanitized, privateRoot)) {
    return sanitized;
  }
  if (_requiresPrivilegedDirectoryAccess(mapped)) {
    return root;
  }
  if (!isSharedStorageVolumePath(mapped)) {
    return root;
  }
  return mapped;
}

/// 目录浏览页的父路径；普通模式下不允许退到共享卷之外。
///
/// 返回 `null` 表示没有可展示的“上一层”。Root/Shizuku 模式可以一直退到 `/`。
String? directoryBrowserParentFor(
  String path, {
  required bool allowAboveSharedRoot,
  String root = kAndroidDefaultSharedStorageRoot,
  String? appPrivateRoot,
}) {
  final sanitized = sanitizeDirectoryBrowserPath(path);
  final parentPath = _parentDirectoryPath(sanitized);
  if (parentPath == null) {
    return null;
  }
  if (allowAboveSharedRoot) {
    return parentPath;
  }
  final privateRoot = _sanitizedPrivateRoot(appPrivateRoot);
  if (privateRoot != null && _isSameOrChildPath(parentPath, privateRoot)) {
    return parentPath;
  }
  if (isSharedStorageVolumePath(parentPath)) {
    return parentPath;
  }
  return null;
}

/// 浏览页从系统权限页返回时，是否需要重查共享存储权限。
///
/// Root/Shizuku 模式不依赖共享存储；**下载目的地在本应用私有目录下**时由
/// dart:io 直接读写，也不依赖共享存储。两者都要短路，否则 A10 未授权 /
/// A11 未给 all-files 时，一个本来能正常浏览的私有目录会在 resume 后
/// 被误判成“存储权限已失效”。
bool shouldCheckSharedStorageOnResume({
  required DirectoryBrowserPurpose purpose,
  required String currentPath,
  required String? appPrivateRoot,
  required bool allowAboveSharedRoot,
}) {
  if (allowAboveSharedRoot) {
    return false;
  }
  if (purpose != DirectoryBrowserPurpose.downloadDestination) {
    return true;
  }
  final privateRoot = _sanitizedPrivateRoot(appPrivateRoot);
  if (privateRoot == null) {
    return true;
  }
  final sanitized = sanitizeDirectoryBrowserPath(currentPath);
  return !_isSameOrChildPath(sanitized, privateRoot);
}

/// 下载目的地保存前的规范化。
///
/// **平台守卫优先**：非 Android 只 trim，不补前导斜杠、不映射 Android 别名，
/// 否则 `D:/Downloads` 会被改成 `/D:/Downloads`。
String normalizeDownloadDestinationPath(
  String path, {
  String root = kAndroidDefaultSharedStorageRoot,
  String? appPrivateRoot,
  bool? isAndroid,
}) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) {
    return '';
  }
  final android = isAndroid ?? App.isAndroid;
  if (!android) {
    return trimmed;
  }
  final sanitized = sanitizeDirectoryBrowserPath(trimmed);
  if (sanitized.isEmpty) {
    return '';
  }
  final mapped = mapSharedStorageMountAlias(sanitized, root: root) ?? sanitized;
  final privateRoot = _sanitizedPrivateRoot(appPrivateRoot);
  if (privateRoot != null && _isSameOrChildPath(sanitized, privateRoot)) {
    return sanitized;
  }
  if (isSharedStorageVolumePath(mapped)) {
    return mapped;
  }
  return root;
}

/// 只读来源（原应用目录 / 本地漫画路径）的 Android 路径归一。
///
/// 只做别名映射，**不**像 [normalizeDownloadDestinationPath] 那样把
/// `/data/user/0/...` 钳到共享存储根 —— 那些路径正是只读来源要用的。
String normalizeReadOnlySourcePath(
  String path, {
  String root = kAndroidDefaultSharedStorageRoot,
  bool? isAndroid,
}) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) {
    return '';
  }
  final android = isAndroid ?? App.isAndroid;
  if (!android) {
    return trimmed;
  }
  final sanitized = sanitizeDirectoryBrowserPath(trimmed);
  if (sanitized.isEmpty) {
    return '';
  }
  return mapSharedStorageMountAlias(sanitized, root: root) ?? sanitized;
}

bool _prefersManageAllFilesMode(String? path) {
  final normalized = _normalizeDirectoryPath(path ?? '');
  if (normalized == '/' || normalized.isEmpty) {
    return false;
  }
  if (_requiresPrivilegedDirectoryAccess(normalized)) {
    return false;
  }
  return normalized.startsWith('/storage/') || normalized.startsWith('/sdcard');
}

bool _isAndroidDataLikePath(String path) {
  final normalized = _normalizeDirectoryPath(path);
  return normalized == '/storage/emulated/0/Android/data' ||
      normalized.startsWith('/storage/emulated/0/Android/data/') ||
      normalized == '/sdcard/Android/data' ||
      normalized.startsWith('/sdcard/Android/data/');
}

bool _isAndroidDataRootPath(String path) {
  final normalized = _normalizeDirectoryPath(path);
  return normalized == '/storage/emulated/0/Android/data' ||
      normalized == '/sdcard/Android/data';
}

bool _requiresPrivilegedDirectoryAccess(String path) {
  final normalized = _normalizeDirectoryPath(path);
  return normalized.startsWith('/data/') ||
      normalized == '/data' ||
      normalized.startsWith('/data_mirror/') ||
      normalized == '/data_mirror' ||
      _isAndroidDataLikePath(normalized);
}

String _directoryNameFromPath(String path) {
  final normalized = _normalizeDirectoryPath(path);
  if (normalized == '/') {
    return '/';
  }
  final segments = normalized.split('/')..removeWhere((e) => e.isEmpty);
  return segments.isEmpty ? '/' : segments.last;
}

/// 校验“新建文件夹”的输入名称。
///
/// 合法时返回 `null`，否则返回可直接展示给用户的错误文案。
///
/// 只做与文件系统语义相关的必要校验：空名、路径分隔符、`.`/`..`、控制字符
/// 以及单个路径段的字节上限。重名与“同名文件”由调用方结合当前目录列表判断，
/// 因为那需要一次目录枚举，放在这里会导致弹窗与列表状态不同步。
String? validateNewDirectoryName(String name) {
  final trimmed = name.trim();
  if (trimmed.isEmpty) {
    return '文件夹名称不能为空';
  }
  if (trimmed == '.' || trimmed == '..') {
    return '文件夹名称不能是 . 或 ..';
  }
  if (trimmed.contains('/') || trimmed.contains('\\')) {
    return '文件夹名称不能包含 / 或 \\';
  }
  if (trimmed.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
    return '文件夹名称不能包含控制字符';
  }
  // ext4 / f2fs 的单个路径段上限是 255 字节，中文按 UTF-8 算 3 字节。
  if (utf8.encode(trimmed).length > 255) {
    return '文件夹名称过长';
  }
  return null;
}

/// 在 [parentPath] 下拼接新建文件夹的完整路径。
String resolveNewDirectoryPath(String parentPath, String name) {
  return _joinDirectoryPath(
    _normalizeDirectoryPath(parentPath),
    name.trim(),
  );
}

Future<List<_DirectoryBrowserEntry>> _listEntriesWithDartIo(String path) async {
  final directory = Directory(path);
  if (!await directory.exists()) {
    throw Exception('目录不存在或当前应用不可访问'.tl);
  }
  final entries = <_DirectoryBrowserEntry>[];
  await for (final entity in directory.list(followLinks: false)) {
    if (entity is! Directory && entity is! File) {
      continue;
    }
    final segments = entity.uri.pathSegments
        .where((segment) => segment.isNotEmpty)
        .toList(growable: false);
    if (segments.isEmpty) {
      continue;
    }
    final name = segments.last.trim();
    if (name.isEmpty) {
      continue;
    }
    entries.add(
      _DirectoryBrowserEntry(
        name: name,
        path: entity.path.replaceAll('\\', '/'),
        isDirectory: entity is Directory,
      ),
    );
  }
  entries.sort((a, b) {
    if (a.isDirectory != b.isDirectory) {
      return a.isDirectory ? -1 : 1;
    }
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  });
  return entries;
}

Future<List<_DirectoryBrowserEntry>> _listEntriesWithRoot(String path) async {
  final items = await _AndroidStorageAccessController.instance
      .listDirectoryEntriesWithRoot(_normalizeDirectoryPath(path));
  return items
      .map(
        (item) => _DirectoryBrowserEntry(
          name: item['name'] ?? '',
          path: _joinDirectoryPath(path, item['name'] ?? ''),
          isDirectory: item['type'] == 'directory',
        ),
      )
      .where((item) => item.name.trim().isNotEmpty)
      .toList(growable: false);
}

Future<List<_DirectoryBrowserEntry>> _listEntriesWithShizuku(
    String path) async {
  final normalizedPath = _normalizeDirectoryPath(path);
  final controller = _AndroidStorageAccessController.instance;
  List<Map<String, String>> items;
  if (_isAndroidDataRootPath(normalizedPath)) {
    try {
      items = await controller.listAndroidDataDirectoryWithShizuku();
    } catch (_) {
      items = await controller.listDirectoryEntriesWithShizuku(normalizedPath);
    }
  } else {
    items = await controller.listDirectoryEntriesWithShizuku(normalizedPath);
  }
  return items
      .map(
        (item) => _DirectoryBrowserEntry(
          name: item['name'] ?? '',
          path: _joinDirectoryPath(path, item['name'] ?? ''),
          isDirectory: item['type'] == 'directory',
        ),
      )
      .where((item) => item.name.trim().isNotEmpty)
      .toList(growable: false);
}

/// 权限门禁：判断当前用途在该存储状态下是否允许打开目录浏览器。
///
/// 关键约束：
/// - 只读来源 + Root/Shizuku 必须**先**放行，否则 `mode=unavailable` 时特权
///   通道会被误判成 blocked；
/// - 下载目的地即使有 Root/Shizuku 也不能放行：它们只提供只读文件服务；
/// - legacy 模式下 `granted=true` 但 `isLegacy=false` 一律 blocked。
DirectoryBrowsePermissionGate resolveDirectoryBrowsePermissionGate({
  required AndroidStorageAccessStatus status,
  required DirectoryBrowserPurpose purpose,
  required bool hasShizukuAccess,
  required bool hasRootAccess,
}) {
  // 只读用途（含 pickFile）先由特权只读通道放行：为了导入一个文件不应强制
  // 用户去开“所有文件访问权限”，Root/Shizuku 的只读能力就够列目录、读文件。
  if (isReadOnlyDirectoryBrowserPurpose(purpose) &&
      (hasRootAccess || hasShizukuAccess)) {
    return DirectoryBrowsePermissionGate.allowed;
  }
  if (!status.available) {
    return DirectoryBrowsePermissionGate.blockedUnavailable;
  }
  switch (status.mode) {
    case AndroidStorageAccessMode.legacy:
      if (!status.isLegacy) {
        return DirectoryBrowsePermissionGate.blockedLegacyNotActive;
      }
      if (status.granted) {
        return DirectoryBrowsePermissionGate.allowed;
      }
      if (status.canRequest) {
        return DirectoryBrowsePermissionGate.needsLegacyPermission;
      }
      return DirectoryBrowsePermissionGate.blockedUnavailable;
    case AndroidStorageAccessMode.manageAllFiles:
      return status.granted
          ? DirectoryBrowsePermissionGate.allowed
          : DirectoryBrowsePermissionGate.needsAllFilesPermission;
    case AndroidStorageAccessMode.unavailable:
      return DirectoryBrowsePermissionGate.blockedUnavailable;
  }
}

/// 在目录里做一次真实写探针：写文件 → 回读 → 删除。
///
/// 只看“写入没抛异常”不够：scoped storage 下可能出现调用成功但文件根本没
/// 落盘的情况，所以必须回读确认存在再删除。任何异常都视为不可写。
///
/// 探针文件清理失败只记日志、不吞掉证据；如果目录是本次探针新建的、且写入
/// 失败，会尽量删掉这个空目录，避免在共享存储里留下空壳。
Future<bool> probeWritableDirectory(String path) async {
  final trimmed = path.trim();
  if (trimmed.isEmpty) {
    return false;
  }
  final directory = Directory(trimmed);
  final probePath =
      '${directory.path}${Platform.pathSeparator}.picakeep_write_probe_${DateTime.now().microsecondsSinceEpoch}';
  final probe = File(probePath);
  var existedBefore = false;
  var writable = false;
  try {
    existedBefore = await directory.exists();
    await directory.create(recursive: true);
    await probe.writeAsString('picakeep', flush: true);
    if (await probe.exists()) {
      writable = await probe.readAsString() == 'picakeep';
    }
  } catch (_) {
    writable = false;
  }
  try {
    if (await probe.exists()) {
      await probe.delete();
    }
  } catch (e) {
    LogManager.addLog(
      LogLevel.warning,
      'StorageProbe',
      'Failed to clean up write probe $probePath: $e',
    );
  }
  if (!writable && !existedBefore) {
    try {
      if (await directory.exists()) {
        final empty = await directory.list(followLinks: false).isEmpty;
        if (empty) {
          await directory.delete();
        }
      }
    } catch (_) {}
  }
  return writable;
}

Future<void> _showDownloadDestinationNotWritableDialog(
  BuildContext context,
  String label,
) async {
  if (!context.mounted) {
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('@label不可写'.tlParams({'label': label})),
      content: Text(
        '目录不存在、当前应用没有写权限，或系统静默拦截了写入。\n\n'
                '请换一个共享存储目录（例如内部存储下的 Download），或检查系统存储权限后重试。'
            .tl,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text('知道了'.tl),
        ),
      ],
    ),
  );
}

/// 所有下载目的地保存入口的统一守卫：权限 gate + 目录创建 + 写探针。
///
/// 返回 `false` 表示调用方必须保持原设置不变。空串（应用内默认目录）与
/// 本应用私有目录直接放行到写探针；非 Android 直接返回 true，不碰 Android
/// 路径，也不创建探针目录。
Future<bool> ensureWritableDownloadDestination(
  BuildContext context,
  String path, {
  String label = '下载目录',
  bool? isAndroid,
}) async {
  final android = isAndroid ?? App.isAndroid;
  if (!android) {
    return true;
  }
  final appPrivateRoot = _androidAppPrivateRoot();
  final normalized = normalizeDownloadDestinationPath(
    path,
    appPrivateRoot: appPrivateRoot,
  );
  if (normalized.isEmpty) {
    // 空串 == 应用内默认目录，由 download.dart 自己解析。
    return true;
  }
  final sanitizedPrivateRoot = _sanitizedPrivateRoot(appPrivateRoot);
  final isPrivate = sanitizedPrivateRoot != null &&
      _isSameOrChildPath(normalized, sanitizedPrivateRoot);
  if (!isPrivate) {
    final controller = _AndroidStorageAccessController.instance;
    var status = await controller.getStorageAccessStatus();
    if (!context.mounted) {
      return false;
    }
    var gate = resolveDirectoryBrowsePermissionGate(
      status: status,
      purpose: DirectoryBrowserPurpose.downloadDestination,
      hasShizukuAccess: false,
      hasRootAccess: false,
    );
    if (gate == DirectoryBrowsePermissionGate.needsLegacyPermission) {
      // 保存入口与浏览入口共用同一套申请流程：先申请、再重新取状态重判，
      // 不能只给一个“去设置”让用户自己找。
      final granted = await _requestLegacyStoragePermissionWithDialog(context);
      if (!granted || !context.mounted) {
        return false;
      }
      status = await controller.getStorageAccessStatus();
      if (!context.mounted) {
        return false;
      }
      gate = resolveDirectoryBrowsePermissionGate(
        status: status,
        purpose: DirectoryBrowserPurpose.downloadDestination,
        hasShizukuAccess: false,
        hasRootAccess: false,
      );
    }
    if (gate != DirectoryBrowsePermissionGate.allowed) {
      final retry =
          await _showStorageGateBlockedDialog(context, gate: gate, status: status);
      if (!retry || !context.mounted) {
        return false;
      }
      status = await controller.getStorageAccessStatus();
      if (!context.mounted) {
        return false;
      }
      gate = resolveDirectoryBrowsePermissionGate(
        status: status,
        purpose: DirectoryBrowserPurpose.downloadDestination,
        hasShizukuAccess: false,
        hasRootAccess: false,
      );
      if (gate != DirectoryBrowsePermissionGate.allowed) {
        // 第二次弹窗隐藏“重试”，避免返回的 true 被忽略成死按钮。
        await _showStorageGateBlockedDialog(
          context,
          gate: gate,
          status: status,
          allowRetry: false,
        );
        return false;
      }
    }
  }
  final writable = await probeWritableDirectory(normalized);
  if (!writable) {
    if (!context.mounted) {
      return false;
    }
    await _showDownloadDestinationNotWritableDialog(context, label);
    return false;
  }
  return true;
}

/// 按门禁结果给用户可操作的说明。
///
/// 返回值表示用户是否点了“重试”（只有 `blockedUnavailable` 提供），调用方
/// 应重新取状态、重判 gate。刻意不在 `blockedLegacyNotActive` 里给“去设置”
/// 按钮：系统应用详情页没有可以修复 legacy 的开关，跳过去只会让用户以为
/// 是自己没授权；Shizuku 入口也只在确实安装了 Shizuku 时显示。
Future<bool> _showStorageGateBlockedDialog(
  BuildContext context, {
  required DirectoryBrowsePermissionGate gate,
  required AndroidStorageAccessStatus status,
  bool allowRetry = true,
}) async {
  final controller = _AndroidStorageAccessController.instance;
  String title;
  String message;
  var showSettings = false;
  var showShizuku = false;
  var showRetry = false;
  switch (gate) {
    case DirectoryBrowsePermissionGate.needsLegacyPermission:
      title = '需要存储权限';
      message = 'Android 10 及以下读写共享存储需要“存储”权限（与 Root/Shizuku 无关）。'
          '请授予后重试。';
      showSettings = true;
    case DirectoryBrowsePermissionGate.needsAllFilesPermission:
      title = '需要所有文件访问权限';
      message = 'Android 11 及以上写入共享存储需要“所有文件访问权限”。'
          '请在系统设置里授予后重试。';
      showSettings = true;
    case DirectoryBrowsePermissionGate.blockedLegacyNotActive:
      title = '系统未启用兼容存储（legacy）';
      message = '即使已授予存储权限，系统仍可能没有启用兼容存储（legacy），'
          '裸路径会被 scoped storage 拦截。\n\n'
          'Root/Shizuku 只能提供只读浏览，不能替代下载写入权限；'
          '如需写入，请改用系统 SAF 目录选择器、换 ROM 或换设备。';
      showShizuku = await controller.isShizukuAvailable();
    case DirectoryBrowsePermissionGate.blockedUnavailable:
      title = '无法确认存储权限状态';
      message = '读取系统存储权限状态失败，暂时无法判断能否读写共享存储。'
          '可以重试，或“去设置”检查权限后再回来。';
      showSettings = true;
      // 第二次弹窗不再给“重试”，避免出现点了没反应的死按钮。
      showRetry = allowRetry;
    case DirectoryBrowsePermissionGate.allowed:
      return false;
  }
  if (!context.mounted) {
    return false;
  }
  final retry = await showDialog<bool>(
    context: context,
    builder: (dialogContext) {
      return AlertDialog(
        title: Text(title.tl),
        content: SingleChildScrollView(child: Text(message.tl)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('知道了'.tl),
          ),
          if (showRetry)
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text('重试'.tl),
            ),
          if (showShizuku)
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop(false);
                unawaited(controller.openShizukuApp());
              },
              child: Text('去 Shizuku 设置'.tl),
            ),
          if (showSettings)
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop(false);
                unawaited(controller.openStorageAccessSettings());
              },
              child: Text('去设置'.tl),
            ),
        ],
      );
    },
  );
  return retry ?? false;
}

/// 门禁要求 legacy 权限时的申请流程：说明 → 系统权限框 → 永久拒绝引导。
Future<bool> _requestLegacyStoragePermissionWithDialog(
  BuildContext context,
) async {
  final action = await showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('需要存储权限'.tl),
      content: Text(
        'Android 10 及以下读取共享存储需要“存储”权限；这是系统权限，'
                '与 Root/Shizuku 无关。授予后才能列出共享存储目录并写入下载文件。'
            .tl,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text('取消'.tl),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop('grant'),
          child: Text('去授权'.tl),
        ),
      ],
    ),
  );
  if (action != 'grant' || !context.mounted) {
    return false;
  }
  final result = await _AndroidStorageAccessController.instance
      .requestLegacyStoragePermission();
  if (!context.mounted) {
    return false;
  }
  if (result.granted) {
    return true;
  }
  final permanentlyDenied = result.permanentlyDenied;
  final openSettings = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(permanentlyDenied ? '权限被永久拒绝'.tl : '未获得存储权限'.tl),
      content: Text(
        permanentlyDenied
            ? '请在系统应用详情的“权限 → 存储”里手动允许，然后回到应用重试。'
            : '本次没有授予存储权限；可以稍后再次长按“浏览”重试。'
                .tl,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text('知道了'.tl),
        ),
        if (permanentlyDenied)
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('去设置'.tl),
          ),
      ],
    ),
  );
  if (openSettings == true && context.mounted) {
    await _AndroidStorageAccessController.instance.openStorageAccessSettings();
  }
  return false;
}

/// 打开内置文件/目录浏览器。
///
/// 返回值语义按 [purpose] 分：
/// - [DirectoryBrowserPurpose.pickFile]：用户选中的**文件**完整路径；
/// - 其它用途：用户选中的**目录**完整路径。
///
/// [fileExtensions] 仅对 [DirectoryBrowserPurpose.pickFile] 生效（例如
/// `['picadata']`），`null` = 不过滤。过滤统一在 UI 层做，三种权限来源
/// （manageAllFiles / Shizuku / Root）的列表都会被覆盖。
///
/// 非 Android 直接返回 `null`（调用方保留自己的系统选择器回退）。
Future<String?> openInternalDirectoryBrowser(
  BuildContext context, {
  required String title,
  required DirectoryBrowserPurpose purpose,
  String? initialPath,
  List<String>? fileExtensions,
  bool rootNavigator = true,
}) async {
  if (!App.isAndroid) {
    return null;
  }
  final controller = _AndroidStorageAccessController.instance;
  final appPrivateRoot = _androidAppPrivateRoot();
  final initialSanitized = sanitizeDirectoryBrowserPath(initialPath ?? '');
  final sanitizedPrivateRoot = _sanitizedPrivateRoot(appPrivateRoot);
  final isPrivateDestination =
      purpose == DirectoryBrowserPurpose.downloadDestination &&
          sanitizedPrivateRoot != null &&
          initialSanitized.isNotEmpty &&
          _isSameOrChildPath(initialSanitized, sanitizedPrivateRoot);

  var hasShizukuAccess = false;
  var hasRootAccess = false;
  var status = await controller.getStorageAccessStatus();
  if (!context.mounted) {
    return null;
  }
  if (!isPrivateDestination) {
    // `_prefersManageAllFilesMode` 只在下载目的地生效：普通共享卷不需要为
    // Root/Shizuku 做探测；只读用途不得因为路径以 /storage/ 开头就抑制它们。
    final probePrivileged =
        isReadOnlyDirectoryBrowserPurpose(purpose) ||
            !_prefersManageAllFilesMode(initialPath);
    hasShizukuAccess = probePrivileged && _isAndroidShizukuModeEnabled()
        ? await controller.hasShizukuPermission()
        : false;
    hasRootAccess = probePrivileged && _isAndroidRootModeEnabled()
        ? await _requestAndroidRootAccess()
        : false;
    if (!context.mounted) {
      return null;
    }
    var gate = resolveDirectoryBrowsePermissionGate(
      status: status,
      purpose: purpose,
      hasShizukuAccess: hasShizukuAccess,
      hasRootAccess: hasRootAccess,
    );
    if (gate == DirectoryBrowsePermissionGate.needsLegacyPermission) {
      final granted = await _requestLegacyStoragePermissionWithDialog(context);
      if (!granted || !context.mounted) {
        return null;
      }
      status = await controller.getStorageAccessStatus();
      if (!context.mounted) {
        return null;
      }
      gate = resolveDirectoryBrowsePermissionGate(
        status: status,
        purpose: purpose,
        hasShizukuAccess: hasShizukuAccess,
        hasRootAccess: hasRootAccess,
      );
    }
    if (gate != DirectoryBrowsePermissionGate.allowed) {
      final retry = await _showStorageGateBlockedDialog(
        context,
        gate: gate,
        status: status,
      );
      if (!retry || !context.mounted) {
        return null;
      }
      status = await controller.getStorageAccessStatus();
      if (!context.mounted) {
        return null;
      }
      gate = resolveDirectoryBrowsePermissionGate(
        status: status,
        purpose: purpose,
        hasShizukuAccess: hasShizukuAccess,
        hasRootAccess: hasRootAccess,
      );
      if (gate != DirectoryBrowsePermissionGate.allowed) {
        // 第二次弹窗隐藏“重试”，避免返回的 true 被忽略成死按钮。
        await _showStorageGateBlockedDialog(
          context,
          gate: gate,
          status: status,
          allowRetry: false,
        );
        return null;
      }
    }
  }
  debugPrint(
    '[PicaKeep][Storage] sdk=${status.sdkInt} mode=${status.mode.name} '
    'granted=${status.granted} isLegacy=${status.isLegacy} '
    'purpose=${purpose.name} path=${initialPath ?? ''}',
  );
  if (!context.mounted) {
    return null;
  }
  // 下载目的地只能走共享存储写通道；Root/Shizuku 只读能力仅在只读用途中开放，
  // 否则用户会在下载目录里浏览到 /data 却根本写不进去。
  final readOnlyPurpose = isReadOnlyDirectoryBrowserPurpose(purpose);
  final allowRootForPage = readOnlyPurpose && hasRootAccess;
  final allowShizukuForPage = readOnlyPurpose && hasShizukuAccess;
  final hasSharedStorageWriteAccess = status.available &&
      status.granted &&
      (status.mode == AndroidStorageAccessMode.manageAllFiles ||
          status.isLegacy);
  final browseMode = allowRootForPage
      ? _AndroidDirectoryBrowseMode.root
      : allowShizukuForPage
          ? _AndroidDirectoryBrowseMode.shizuku
          : _AndroidDirectoryBrowseMode.manageAllFiles;
  return Navigator.of(context, rootNavigator: rootNavigator).push<String>(
    MaterialPageRoute(
      builder: (_) => _InternalDirectoryBrowserPage(
        title: title,
        initialPath: initialPath,
        browseMode: browseMode,
        allowManageAllFiles:
            hasSharedStorageWriteAccess || isPrivateDestination,
        allowShizuku: allowShizukuForPage,
        allowRoot: allowRootForPage,
        sharedStorageRoot: status.externalStorageRoot,
        androidSdkInt: status.sdkInt,
        purpose: purpose,
        fileExtensions: fileExtensions,
      ),
    ),
  );
}

/// “新建文件夹”输入弹窗。
///
/// 只负责收集名称、做格式校验与提交中状态；真正的创建（重名判断 + 落盘）
/// 由 [onSubmit] 回调完成，成功后弹窗 pop 出新建目录的完整路径。
class _CreateFolderDialog extends StatefulWidget {
  const _CreateFolderDialog({
    required this.parentPath,
    required this.onSubmit,
  });

  final String parentPath;

  /// 返回 `null` 表示创建成功，否则返回给用户看的错误文案。
  final Future<String?> Function(String name) onSubmit;

  @override
  State<_CreateFolderDialog> createState() => _CreateFolderDialogState();
}

class _CreateFolderDialogState extends State<_CreateFolderDialog> {
  late final TextEditingController _controller;
  String? _errorText;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) {
      return;
    }
    final name = _controller.text.trim();
    final validationError = validateNewDirectoryName(name);
    if (validationError != null) {
      setState(() => _errorText = validationError.tl);
      return;
    }
    setState(() {
      _submitting = true;
      _errorText = null;
    });
    final error = await widget.onSubmit(name);
    if (!mounted) {
      return;
    }
    if (error != null) {
      setState(() {
        _submitting = false;
        _errorText = error;
      });
      return;
    }
    Navigator.of(context).pop(resolveNewDirectoryPath(widget.parentPath, name));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text('新建文件夹'.tl),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            enabled: !_submitting,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: '文件夹名称'.tl,
              hintText: '例如 PicaKeep',
              errorText: _errorText,
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            '创建位置：${_normalizeDirectoryPath(widget.parentPath)}',
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          child: Text('取消'.tl),
        ),
        FilledButton(
          onPressed: _submitting ? null : _submit,
          child: _submitting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text('创建'.tl),
        ),
      ],
    );
  }
}

/// 文件夹浏览页底部的三个操作按钮：展开预设路径 / 新建文件夹 / 选择当前文件夹。
///
/// 单独抽成公开组件，是因为**这一行在窄屏上极易挤到换行**：三个按钮的文案、
/// 字号与内边距共同决定放不放得下。集中在一处才好调，也才能把它单独渲染出来
/// 量实际宽度、出预览图（见 `test/ui_preview/directory_browser_actions_preview_test.dart`），
/// 不必每次都装到手机上用眼睛判断。
///
/// 选文件用途（`pickFile`）只改第三个按钮的文案/可用性，**默认参数下行为与
/// 之前一字不差**（既有 4 处目录用途依赖这一点）。
class DirectoryBrowserActionRow extends StatelessWidget {
  const DirectoryBrowserActionRow({
    super.key,
    required this.showPresetRoots,
    required this.actionsEnabled,
    required this.onTogglePresetRoots,
    required this.onCreateFolder,
    required this.onSelectCurrentFolder,
    this.selectButtonLabel,
    this.selectButtonTooltip,
    this.selectButtonIcon,
    this.selectButtonEnabled,
  });

  /// 预设路径是否已展开（决定第一个按钮的图标与文案）。
  final bool showPresetRoots;

  /// 目录尚未加载完时禁用"新建"与"选择"。
  final bool actionsEnabled;

  final VoidCallback onTogglePresetRoots;
  final VoidCallback onCreateFolder;
  final VoidCallback onSelectCurrentFolder;

  /// 第三个按钮的文案覆盖（`null` = 「选择文件夹」）。
  final String? selectButtonLabel;

  /// 第三个按钮的 Tooltip 覆盖（`null` = 「选择当前文件夹」）。
  final String? selectButtonTooltip;

  /// 第三个按钮的图标覆盖（`null` = 对勾）。
  final IconData? selectButtonIcon;

  /// 第三个按钮是否可点；`null` = 恒可点（目录用途）。
  ///
  /// pickFile 用途下由调用方传“是否已选中目标文件”——未选时按钮必须是**禁用
  /// 态**，否则用户会点一个不返回任何东西的按钮。
  final bool? selectButtonEnabled;

  /// 按钮统一高度：三个按钮等高，换行后两行间距才整齐。
  static const double buttonHeight = 48;

  /// 按钮之间的间隔（水平与垂直共用）。
  static const double buttonSpacing = 8;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: buttonSpacing,
      runSpacing: buttonSpacing,
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _buildTogglePresetButton(),
        _buildCreateFolderButton(),
        _buildSelectCurrentFolderButton(),
      ],
    );
  }

  Widget _buildTogglePresetButton() {
    // 文案从「展开预设路径」收到「预设路径」：展开/收起由图标表达，
    // 状态语义不丢，但省下的两个字是这一行能不能单行放下的关键。
    return SizedBox(
      height: buttonHeight,
      child: Tooltip(
        message: (showPresetRoots ? '收起预设路径' : '展开预设路径').tl,
        child: ActionChip(
          avatar: Icon(
            showPresetRoots ? Icons.expand_less : Icons.expand_more,
            size: 16,
          ),
          label: Text(
            '预设路径'.tl,
            style: const TextStyle(fontSize: 11),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          onPressed: onTogglePresetRoots,
          visualDensity: VisualDensity.compact,
        ),
      ),
    );
  }

  Widget _buildCreateFolderButton() {
    return SizedBox(
      height: buttonHeight,
      child: Tooltip(
        message: '新建文件夹'.tl,
        child: ActionChip(
          avatar: const Icon(Icons.create_new_folder_outlined, size: 16),
          label: Text(
            '新建'.tl,
            style: const TextStyle(fontSize: 11),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
          onPressed: actionsEnabled ? onCreateFolder : null,
          visualDensity: VisualDensity.compact,
        ),
      ),
    );
  }

  Widget _buildSelectCurrentFolderButton() {
    // 外层 SizedBox 是必要的：`visualDensity: compact` 会把
    // `minimumSize` 的高度抵消掉 8 dp（实测 48 → 40），
    // 按钮会比另外两个矮一截。这里统一钉到 buttonHeight。
    return SizedBox(
      height: buttonHeight,
      child: Tooltip(
        message: selectButtonTooltip ?? '选择当前文件夹'.tl,
        child: FilledButton.tonalIcon(
          onPressed: (selectButtonEnabled ?? true)
              ? onSelectCurrentFolder
              : null,
          icon: Icon(selectButtonIcon ?? Icons.check, size: 18),
          label: Text(selectButtonLabel ?? '选择文件夹'.tl),
          style: FilledButton.styleFrom(
            visualDensity: VisualDensity.compact,
            minimumSize: const Size(0, buttonHeight),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          ),
        ),
      ),
    );
  }
}

/// 目录读取失败的分类结果。
class DirectoryReadFailure {
  const DirectoryReadFailure({
    required this.permissionDenied,
    required this.rawError,
  });

  final bool permissionDenied;
  final String rawError;
}

/// 把一次目录读取异常归类成“是否权限问题”。
///
/// `errno=13` 也可能是 SELinux/属主问题，所以文案只说“没有权限或不允许访问”，
/// 不一口断定是没申请权限；原始异常必须保留给用户复制。
DirectoryReadFailure classifyDirectoryReadError(Object error) {
  final raw = error.toString().trim();
  final lower = raw.toLowerCase();
  final permissionDenied = raw.contains('errno = 13') ||
      raw.contains('errno=13') ||
      lower.contains('permission denied') ||
      lower.contains('eacces') ||
      lower.contains('operation not permitted');
  return DirectoryReadFailure(
    permissionDenied: permissionDenied,
    rawError: raw,
  );
}

/// 目录读取失败卡片。
///
/// 抽成公开 widget 是为了能脱离整个浏览页单独渲染/测试：授权按钮的文案与
/// 出现条件属于产品契约，不应该只能靠真机点按确认。
class DirectoryReadErrorCard extends StatelessWidget {
  const DirectoryReadErrorCard({
    super.key,
    required this.message,
    required this.permissionDenied,
    required this.mode,
    required this.onRefresh,
    this.onGrantAccess,
    this.rawError,
  });

  final String message;
  final bool permissionDenied;
  final DirectoryReadErrorMode mode;
  final VoidCallback onRefresh;
  final VoidCallback? onGrantAccess;
  final String? rawError;

  String get _grantLabel => switch (mode) {
        DirectoryReadErrorMode.normal => '去授权',
        DirectoryReadErrorMode.shizuku => '检查 Shizuku 授权',
        DirectoryReadErrorMode.root => '检查 Root 授权',
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final raw = rawError?.trim() ?? '';
    return Padding(
      padding: const EdgeInsets.all(16),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: Card.outlined(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Center(
                  child: Icon(Icons.error_outline, size: 48, color: Colors.red),
                ),
                const SizedBox(height: 12),
                Text(
                  '目录读取失败'.tl,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text(message.tl, style: theme.textTheme.bodyMedium),
                if (raw.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  SelectableText(
                    raw,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Center(
                  child: Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (permissionDenied && onGrantAccess != null)
                        FilledButton.tonalIcon(
                          onPressed: onGrantAccess,
                          icon: const Icon(Icons.lock_open, size: 18),
                          label: Text(_grantLabel.tl),
                        ),
                      ElevatedButton(
                        onPressed: onRefresh,
                        child: Text('刷新'.tl),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 目录浏览器测试注入的一项目录内容。
///
/// 生产侧用私有的 `_DirectoryBrowserEntry`；对外只暴露这个轻量记录类型，
/// 让 widget 测试不必依赖 Android 通道或宿主文件系统。
typedef DirectoryBrowserTestEntry = ({
  String name,
  String path,
  bool isDirectory,
});

/// 仅测试用：直接构建目录浏览器页面，并注入目录列表。
///
/// 生产入口是 [openInternalDirectoryBrowser]（含权限 gate / 模式解析）。widget
/// 测试只关心固定视口下的布局，所以这里绕过通道，用 [listEntries] 提供稳定的
/// 目录内容。**不要在生产代码里调用。**
@visibleForTesting
Widget buildInternalDirectoryBrowserPageForTest({
  required String initialPath,
  required String sharedStorageRoot,
  String title = '目录浏览',
  int androidSdkInt = 0,
  bool allowManageAllFiles = true,
  bool allowShizuku = false,
  bool allowRoot = false,
  DirectoryBrowserPurpose purpose = DirectoryBrowserPurpose.readOnlySource,
  List<String>? fileExtensions,
  Future<List<DirectoryBrowserTestEntry>> Function(String path)? listEntries,
}) {
  return _InternalDirectoryBrowserPage(
    title: title,
    initialPath: initialPath,
    browseMode: _AndroidDirectoryBrowseMode.manageAllFiles,
    allowManageAllFiles: allowManageAllFiles,
    allowShizuku: allowShizuku,
    allowRoot: allowRoot,
    sharedStorageRoot: sharedStorageRoot,
    androidSdkInt: androidSdkInt,
    purpose: purpose,
    fileExtensions: fileExtensions,
    debugListEntries: listEntries,
  );
}

class _InternalDirectoryBrowserPage extends StatefulWidget {
  const _InternalDirectoryBrowserPage({
    required this.title,
    required this.initialPath,
    required this.browseMode,
    required this.allowManageAllFiles,
    required this.allowShizuku,
    required this.allowRoot,
    required this.sharedStorageRoot,
    required this.androidSdkInt,
    required this.purpose,
    this.fileExtensions,
    this.debugListEntries,
  });

  final String title;
  final String? initialPath;
  final _AndroidDirectoryBrowseMode browseMode;
  final bool allowManageAllFiles;
  final bool allowShizuku;
  final bool allowRoot;

  /// 设备真实共享存储根（`Environment.getExternalStorageDirectory()`）。
  final String sharedStorageRoot;

  /// 仅用于 UI 文案（Android 10 及以下 / Android 11+），不参与权限判断。
  final int androidSdkInt;

  final DirectoryBrowserPurpose purpose;

  /// 仅 [DirectoryBrowserPurpose.pickFile] 生效：只允许选中这些后缀的文件
  /// （如 `['picadata']`）；`null` / 空 = 不过滤。目录始终可进入、不受影响。
  final List<String>? fileExtensions;

  /// 仅测试注入：非空时替换真实目录枚举，避免 widget 测试依赖设备通道。
  final Future<List<DirectoryBrowserTestEntry>> Function(String path)?
      debugListEntries;

  @override
  State<_InternalDirectoryBrowserPage> createState() =>
      _InternalDirectoryBrowserPageState();
}

class _InternalDirectoryBrowserPageState
    extends State<_InternalDirectoryBrowserPage>
    with WidgetsBindingObserver {
  static const String _shizukuFuseHintPrefsKey =
      'shizuku_fuse_limit_hint_dismissed';

  /// 头部收缩后至少给目录列表保留的高度（约两行目录项）。
  ///
  /// 只有“头部 + 两行列表”放不下时才压缩头部；竖屏/高窗口下头部按内容
  /// 自然高度布局，视觉不变。
  static const double _minDirectoryListHeight = 160;

  /// 头部再矮也保留的可滚动区域，避免极短窗口里操作完全不可达。
  static const double _minDirectoryHeaderHeight = 56;

  static const ValueKey<String> _headerKey =
      ValueKey<String>('internal-directory-browser-header');

  /// 头部可用的最大高度。
  ///
  /// 优先给列表留 [_minDirectoryListHeight]；窗口比“两行列表 + 最小头部”
  /// 还矮时，保底给头部 [_minDirectoryHeaderHeight]（窗口更矮则只能取全部
  /// 可用高度），头部内部滚动，绝不把 `Column` 撑出 overflow。
  static double _headerMaxHeightFor(double availableHeight) {
    final listBudget = availableHeight - _minDirectoryListHeight;
    if (listBudget >= _minDirectoryHeaderHeight) {
      return listBudget;
    }
    return availableHeight < _minDirectoryHeaderHeight
        ? availableHeight
        : _minDirectoryHeaderHeight;
  }

  static const _androidPresetRoots = <String>[
    '/data/user/0',
    '/storage/emulated/0',
    '/sdcard',
    '/storage/emulated/0/Android/data',
    '/data/user/0/com.github.pacalini.pica_comic',
    '/data/data/com.github.pacalini.pica_comic',
    '/storage/emulated/0/Android/data/com.github.pacalini.pica_comic',
  ];

  /// 快捷入口按能力过滤：没有 Root 时不能出现 Root 专属入口，否则点击后
  /// 会静默降级到 manageAllFiles 再抛裸异常。
  List<_DirectoryQuickPath> get _quickPaths {
    return <_DirectoryQuickPath>[
      if (widget.allowRoot)
        const _DirectoryQuickPath(
          label: 'Root/应用目录',
          path: '/data/user/0',
          browseMode: _AndroidDirectoryBrowseMode.root,
        ),
      if (widget.allowShizuku)
        const _DirectoryQuickPath(
          label: 'Shizuku/应用目录',
          path: '/storage/emulated/0/Android/data/',
          browseMode: _AndroidDirectoryBrowseMode.shizuku,
        ),
      if (widget.allowRoot)
        const _DirectoryQuickPath(
          label: '原应用目录',
          path: '/data/user/0/com.github.pacalini.pica_comic',
          browseMode: _AndroidDirectoryBrowseMode.root,
        ),
      _DirectoryQuickPath(
        label: '普通目录',
        path: widget.sharedStorageRoot,
        browseMode: _AndroidDirectoryBrowseMode.manageAllFiles,
      ),
    ];
  }

  late final TextEditingController _searchController;
  late String _currentPath;
  late _AndroidDirectoryBrowseMode _browseMode;
  bool _loading = true;
  bool _showPresetRoots = false;
  bool _shizukuFuseHintDismissed = false;
  bool _permissionDenied = false;
  bool _initialPathWasClamped = false;
  int _pathLoadToken = 0;
  String? _errorText;
  List<_DirectoryBrowserEntry> _children = const <_DirectoryBrowserEntry>[];

  /// pickFile 下**当前选中**的文件路径；null = 未选。
  ///
  /// 语义定成“先点选、再确认”，而不是“点文件立刻返回”：一致于本页既有的
  /// “选文件夹”交互（先浏览到目标，再按底部按钮确认），也让用户能在确认前
  /// 看清完整路径；误触一次不会直接触发导入。
  String? _selectedFilePath;

  bool get _isPickFileMode =>
      widget.purpose == DirectoryBrowserPurpose.pickFile;

  /// 当前条目是否可点：目录永远可进入；pickFile 下“目标扩展名的文件”可选中。
  bool _entryTappable(_DirectoryBrowserEntry entry) {
    if (entry.isDirectory) {
      return true;
    }
    return _isPickFileMode && _fileMatchesFilter(entry.name);
  }

  bool _fileMatchesFilter(String name) =>
      _isPickFileMode &&
      directoryBrowserFileMatchesExtensions(name, widget.fileExtensions);

  /// pickFile 下是否要展示该文件。
  ///
  /// 非目标扩展名的文件**隐藏**而不是置灰：列表里全是无关文件时（比如一个
  /// 装满图片的目录）置灰的噪音比可选项还多，反而看不出“这里没有可导入的包”。
  /// 目录不参与过滤，永远可见。
  bool _entryVisible(_DirectoryBrowserEntry entry) =>
      entry.isDirectory || !_isPickFileMode || _fileMatchesFilter(entry.name);

  List<_DirectoryBrowserEntry> get _visibleChildren => _isPickFileMode
      ? _children.where(_entryVisible).toList(growable: false)
      : _children;

  String? get _appPrivateRoot =>
      widget.purpose == DirectoryBrowserPurpose.downloadDestination
          ? _androidAppPrivateRoot()
          : null;

  bool get _allowAboveSharedRoot =>
      _browseMode == _AndroidDirectoryBrowseMode.root ||
      _browseMode == _AndroidDirectoryBrowseMode.shizuku;

  DirectoryReadErrorMode get _errorMode => switch (_browseMode) {
        _AndroidDirectoryBrowseMode.root => DirectoryReadErrorMode.root,
        _AndroidDirectoryBrowseMode.shizuku =>
          DirectoryReadErrorMode.shizuku,
        _AndroidDirectoryBrowseMode.manageAllFiles =>
          DirectoryReadErrorMode.normal,
      };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 两阶段：先只清洗，再按解析出的模式钳制。顺序不能反 —— 先钳制会把
    // Root/Shizuku 想访问的 `/storage`、`/` 提前改掉。
    _currentPath = _normalizeInitialPath(widget.initialPath);
    _browseMode = _resolveBrowseModeForPath(
      _currentPath,
      preferred: widget.browseMode,
    );
    final clampedPath = clampDirectoryBrowserPathForMode(
      _currentPath,
      allowAboveSharedRoot: _allowAboveSharedRoot,
      root: widget.sharedStorageRoot,
      appPrivateRoot: _appPrivateRoot,
    );
    _initialPathWasClamped = clampedPath != _currentPath;
    _currentPath = clampedPath;
    debugPrint(
      '[PicaKeep][Storage] browse page sdk=${widget.androidSdkInt} '
      'mode=${_browseMode.name} purpose=${widget.purpose.name} '
      'path=$_currentPath clamped=$_initialPathWasClamped',
    );
    _searchController = TextEditingController();
    _searchController.addListener(() {
      if (mounted) {
        setState(() {});
      }
    });
    SharedPreferences.getInstance().then((prefs) {
      if (!mounted) {
        return;
      }
      final dismissed = prefs.getBool(_shizukuFuseHintPrefsKey) ?? false;
      if (dismissed != _shizukuFuseHintDismissed) {
        setState(() => _shizukuFuseHintDismissed = dismissed);
      }
    });
    if (_initialPathWasClamped) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        _showSettingMessage(
          context,
          '已切换到共享存储根目录 ${widget.sharedStorageRoot}',
        );
      });
    }
    _loadCurrentPath();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      return;
    }
    if (!(ModalRoute.of(context)?.isCurrent ?? false)) {
      return;
    }
    // 从系统权限页返回：共享存储模式要先重查状态，再决定是重列还是直接展示
    // 权限失效；Root/Shizuku 模式不依赖共享存储，直接重列即可。
    unawaited(_refreshAfterResume());
  }

  Future<void> _refreshAfterResume() async {
    final needsSharedStorageCheck = shouldCheckSharedStorageOnResume(
      purpose: widget.purpose,
      currentPath: _currentPath,
      appPrivateRoot: _appPrivateRoot,
      allowAboveSharedRoot: _allowAboveSharedRoot,
    );
    if (!needsSharedStorageCheck) {
      await _loadCurrentPath();
      return;
    }
    final status = await _AndroidStorageAccessController.instance
        .getStorageAccessStatus();
    if (!mounted) {
      return;
    }
    final readable = status.available &&
        status.granted &&
        (status.mode == AndroidStorageAccessMode.manageAllFiles ||
            status.isLegacy);
    if (readable) {
      await _loadCurrentPath();
      return;
    }
    setState(() {
      _loading = false;
      _children = const <_DirectoryBrowserEntry>[];
      _errorText = '存储权限已失效，或系统未启用兼容存储（legacy）';
      _permissionDenied = true;
    });
  }

  String _normalizeInitialPath(String? path) {
    final value = path?.trim() ?? '';
    if (value.isEmpty) {
      return widget.sharedStorageRoot;
    }
    final sanitized = sanitizeDirectoryBrowserPath(value);
    return sanitized.isEmpty ? widget.sharedStorageRoot : sanitized;
  }

  _AndroidDirectoryBrowseMode _resolveBrowseModeForPath(
    String path, {
    _AndroidDirectoryBrowseMode? preferred,
  }) {
    final normalized = sanitizeDirectoryBrowserPath(path);
    if (shouldHonorPreferredPrivilegedMode(normalized)) {
      if (preferred == _AndroidDirectoryBrowseMode.root && widget.allowRoot) {
        return _AndroidDirectoryBrowseMode.root;
      }
      if (preferred == _AndroidDirectoryBrowseMode.shizuku &&
          widget.allowShizuku) {
        return _AndroidDirectoryBrowseMode.shizuku;
      }
    }
    if (_requiresPrivilegedDirectoryAccess(normalized)) {
      if (_isAndroidDataLikePath(normalized) && widget.allowShizuku) {
        return _AndroidDirectoryBrowseMode.shizuku;
      }
      if (widget.allowRoot) {
        return _AndroidDirectoryBrowseMode.root;
      }
      if (widget.allowShizuku) {
        return _AndroidDirectoryBrowseMode.shizuku;
      }
    }
    if (widget.allowManageAllFiles) {
      return _AndroidDirectoryBrowseMode.manageAllFiles;
    }
    if (widget.allowRoot) {
      return _AndroidDirectoryBrowseMode.root;
    }
    if (widget.allowShizuku) {
      return _AndroidDirectoryBrowseMode.shizuku;
    }
    return preferred ?? widget.browseMode;
  }

  Future<void> _loadCurrentPath() async {
    final loadToken = ++_pathLoadToken;
    final targetPath = _currentPath;
    if (mounted) {
      setState(() {
        _loading = true;
        _errorText = null;
        _permissionDenied = false;
      });
    }
    try {
      final debugListEntries = widget.debugListEntries;
      var children = debugListEntries != null
          ? <_DirectoryBrowserEntry>[
              for (final entry in await debugListEntries(targetPath))
                _DirectoryBrowserEntry(
                  name: entry.name,
                  path: entry.path,
                  isDirectory: entry.isDirectory,
                ),
            ]
          : switch (_browseMode) {
              _AndroidDirectoryBrowseMode.root =>
                await _listEntriesWithRoot(targetPath),
              _AndroidDirectoryBrowseMode.shizuku =>
                await _listEntriesWithShizuku(targetPath),
              _AndroidDirectoryBrowseMode.manageAllFiles =>
                await _listEntriesWithDartIo(targetPath),
            };
      children = await _injectKnownMissingEntries(
        targetPath,
        children,
      );
      if (!mounted ||
          loadToken != _pathLoadToken ||
          targetPath != _currentPath) {
        return;
      }
      setState(() {
        _children = children;
        _loading = false;
      });
    } catch (e) {
      if (!mounted ||
          loadToken != _pathLoadToken ||
          targetPath != _currentPath) {
        return;
      }
      final failure = classifyDirectoryReadError(e);
      setState(() {
        _children = const <_DirectoryBrowserEntry>[];
        _errorText = failure.rawError;
        _permissionDenied = failure.permissionDenied;
        _loading = false;
      });
    }
  }

  /// 错误卡 CTA：按当前模式走对应的授权途径。
  Future<void> _handleGrantAccess() async {
    final controller = _AndroidStorageAccessController.instance;
    switch (_browseMode) {
      case _AndroidDirectoryBrowseMode.root:
        await _requestAndroidRootAccess(forceRefresh: true);
      case _AndroidDirectoryBrowseMode.shizuku:
        await controller.requestShizukuPermission();
      case _AndroidDirectoryBrowseMode.manageAllFiles:
        final status = await controller.getStorageAccessStatus();
        if (!mounted) {
          return;
        }
        if (status.available &&
            status.mode == AndroidStorageAccessMode.legacy) {
          final result = await controller.requestLegacyStoragePermission();
          if (result.permanentlyDenied) {
            await controller.openStorageAccessSettings();
          }
        } else {
          await controller.openStorageAccessSettings();
        }
    }
    if (!mounted) {
      return;
    }
    await _loadCurrentPath();
  }

  Future<List<_DirectoryBrowserEntry>> _injectKnownMissingEntries(
    String targetPath,
    List<_DirectoryBrowserEntry> children,
  ) async {
    if (_browseMode == _AndroidDirectoryBrowseMode.manageAllFiles ||
        !_isAndroidDataLikePath(targetPath)) {
      return children;
    }

    final existingPaths =
        children.map((entry) => _normalizeDirectoryPath(entry.path)).toSet();
    final injected = <_DirectoryBrowserEntry>[];

    for (final candidatePath in _androidPresetRoots) {
      final normalizedCandidate = _normalizeDirectoryPath(candidatePath);
      if (_parentDirectoryPath(normalizedCandidate) !=
          _normalizeDirectoryPath(targetPath)) {
        continue;
      }
      if (existingPaths.contains(normalizedCandidate)) {
        continue;
      }
      final exists = switch (_browseMode) {
        _AndroidDirectoryBrowseMode.root =>
          await _AndroidStorageAccessController.instance
              .existsWithRoot(normalizedCandidate),
        _AndroidDirectoryBrowseMode.shizuku =>
          await _AndroidStorageAccessController.instance
              .existsWithShizuku(normalizedCandidate),
        _AndroidDirectoryBrowseMode.manageAllFiles => false,
      };
      if (!exists) {
        continue;
      }
      injected.add(
        _DirectoryBrowserEntry(
          name: _directoryNameFromPath(normalizedCandidate),
          path: normalizedCandidate,
          isDirectory: true,
        ),
      );
    }

    if (injected.isEmpty) {
      return children;
    }

    final merged = <_DirectoryBrowserEntry>[
      ...children,
      ...injected,
    ];
    merged.sort((a, b) {
      if (a.isDirectory != b.isDirectory) {
        return a.isDirectory ? -1 : 1;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return merged;
  }

  void _setCurrentPath(String path) {
    _setCurrentPathWithMode(path);
  }

  void _setCurrentPathWithMode(
    String path, {
    _AndroidDirectoryBrowseMode? preferredMode,
  }) {
    final sanitized = sanitizeDirectoryBrowserPath(path);
    final nextMode = _resolveBrowseModeForPath(
      sanitized,
      preferred: preferredMode ?? _browseMode,
    );
    final allowAbove = nextMode == _AndroidDirectoryBrowseMode.root ||
        nextMode == _AndroidDirectoryBrowseMode.shizuku;
    final nextPath = clampDirectoryBrowserPathForMode(
      sanitized,
      allowAboveSharedRoot: allowAbove,
      root: widget.sharedStorageRoot,
      appPrivateRoot: _appPrivateRoot,
    );
    final wasClamped = sanitized.isNotEmpty && nextPath != sanitized;
    if (nextPath == _currentPath) {
      if (nextMode != _browseMode) {
        setState(() {
          _browseMode = nextMode;
        });
      }
      _loadCurrentPath();
      if (wasClamped) {
        _showSettingMessage(
          context,
          '已切换到共享存储根目录 ${widget.sharedStorageRoot}',
        );
      }
      return;
    }
    setState(() {
      _currentPath = nextPath;
      _browseMode = nextMode;
      // 换目录后旧选中必然失效（它在别的目录里），不清掉会让底部按钮
      // 看上去“还能确认”却返回一个当前目录看不见的路径。
      _selectedFilePath = null;
    });
    _searchController.clear();
    _loadCurrentPath();
    if (wasClamped) {
      _showSettingMessage(
        context,
        '已切换到共享存储根目录 ${widget.sharedStorageRoot}',
      );
    }
  }

  void _openEntry(_DirectoryBrowserEntry entry) {
    if (!entry.isDirectory) {
      // pickFile：点文件 = 选中/取消选中，不返回。确认交给底部按钮，
      // 这样误触不会直接触发导入，用户也能先看清完整路径。
      if (_isPickFileMode && _fileMatchesFilter(entry.name)) {
        setState(() {
          _selectedFilePath =
              _selectedFilePath == entry.path ? null : entry.path;
        });
      }
      return;
    }
    _setCurrentPath(entry.path);
  }

  /// pickFile 底部「选择文件」：把**已选中**的文件路径交回调用方。
  ///
  /// 未选中时按钮是禁用态，这里再兜一层：万一状态异常（例如选中后目录被刷新
  /// 删掉了文件），宁可什么都不返回也不返回一个空串。
  void _confirmSelectedFile() {
    final selected = _selectedFilePath;
    if (selected == null || selected.isEmpty) {
      return;
    }
    Navigator.of(context).pop(selected);
  }

  void _openParent() {
    final parent = directoryBrowserParentFor(
      _currentPath,
      allowAboveSharedRoot: _allowAboveSharedRoot,
      root: widget.sharedStorageRoot,
      appPrivateRoot: _appPrivateRoot,
    );
    if (parent == null) {
      return;
    }
    _setCurrentPath(parent);
  }

  /// 在当前目录下新建文件夹，成功后进入该目录。
  Future<void> _showCreateFolderDialog() async {
    final createdPath = await showDialog<String>(
      context: context,
      builder: (dialogContext) => _CreateFolderDialog(
        parentPath: _currentPath,
        onSubmit: _submitNewDirectory,
      ),
    );
    if (createdPath == null || !mounted) {
      return;
    }
    // 弹窗已经关闭，此时提示才不会被对话框盖住。
    _setCurrentPath(createdPath);
    _showSettingMessage(
        context, '已创建文件夹 ${_directoryNameFromPath(createdPath)}');
  }

  /// 返回 `null` 表示创建成功，否则返回展示给用户的错误文案。
  Future<String?> _submitNewDirectory(String name) async {
    final validationError = validateNewDirectoryName(name);
    if (validationError != null) {
      return validationError.tl;
    }
    final trimmed = name.trim();
    // 先用已枚举的列表拦截重名，避免把底层 "File exists" 直接抛给用户。
    for (final child in _children) {
      if (child.name == trimmed) {
        return (child.isDirectory ? '该文件夹已存在' : '同名文件已存在').tl;
      }
    }
    final targetPath = resolveNewDirectoryPath(_currentPath, trimmed);
    try {
      await _createDirectoryAt(targetPath);
    } catch (e) {
      final message = e.toString().replaceFirst('Exception: ', '').trim();
      return message.isEmpty ? '创建文件夹失败'.tl : message;
    }
    return null;
  }

  /// 按当前浏览模式选择落盘方式。
  ///
  /// 优先用 dart:io：在「全部文件访问权限」模式下这样建出来的目录属主是应用
  /// 自己，后续下载走 dart:io 写入不会碰到属主/权限问题。只有在 dart:io
  /// 明确不可用时（`/data` 等受限路径）才回退到 Root / Shizuku 通道。
  ///
  /// 注意两者失败信息不同源：dart:io 抛的是 `FileSystemException`，
  /// 特权通道抛的是原生的中文文案，调用方统一按"展示 message"处理。
  Future<void> _createDirectoryAt(String path) async {
    try {
      final directory = Directory(path);
      if (await directory.exists()) {
        return;
      }
      await directory.create(recursive: true);
      // scoped storage 下 dart:io 存在"调用成功但实际被静默拦截"的情况
      // （见 PrivilegedStorageAccess 的同类处理），回查一次确认。
      // 误判也无害：特权通道对已存在的目录是幂等成功的。
      if (await directory.exists()) {
        return;
      }
    } catch (_) {
      // 交给下面的特权通道。
    }
    final controller = _AndroidStorageAccessController.instance;
    switch (_browseMode) {
      case _AndroidDirectoryBrowseMode.root:
        await controller.createDirectoryWithRoot(path);
      case _AndroidDirectoryBrowseMode.shizuku:
        await controller.createDirectoryWithShizuku(path);
      case _AndroidDirectoryBrowseMode.manageAllFiles:
        throw Exception('当前目录不可写，请先授予存储权限'.tl);
    }
  }

  IconData get _browseModeIcon => switch (_browseMode) {
        _AndroidDirectoryBrowseMode.root => Icons.bolt,
        _AndroidDirectoryBrowseMode.shizuku => Icons.bolt,
        _AndroidDirectoryBrowseMode.manageAllFiles => Icons.folder_open,
      };

  String get _searchKeyword => _searchController.text.trim().toLowerCase();

  List<String> get _pathSegments {
    if (_currentPath == '/') {
      return const <String>['/'];
    }
    final segments = _currentPath
        .split('/')
        .where((segment) => segment.isNotEmpty)
        .toList(growable: false);
    return <String>['/', ...segments];
  }

  List<_DirectoryBrowserEntry> get _filteredChildren {
    // 先按 pickFile 的扩展名规则筛一遍（三种权限来源共用这一处），再叠关键字。
    final keyword = _searchKeyword;
    final source = _visibleChildren;
    if (keyword.isEmpty) {
      return source;
    }
    return source
        .where((child) => child.name.toLowerCase().contains(keyword))
        .toList(growable: false);
  }

  String _pathForSegmentIndex(int index) {
    if (index <= 0) {
      return '/';
    }
    final segments = _pathSegments.skip(1).take(index).toList(growable: false);
    if (segments.isEmpty) {
      return '/';
    }
    return '/${segments.join('/')}';
  }

  Widget _buildBreadcrumbBar(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: theme.colorScheme.surfaceContainerLow,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (var i = 0; i < _pathSegments.length; i++) ...[
              ActionChip(
                avatar:
                    i == 0 ? const Icon(Icons.home_outlined, size: 16) : null,
                label: Text(_pathSegments[i]),
                visualDensity: VisualDensity.compact,
                onPressed: () => _setCurrentPath(_pathForSegmentIndex(i)),
              ),
              if (i != _pathSegments.length - 1)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Icon(
                    Icons.chevron_right,
                    size: 16,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPickFileHint(BuildContext context) {
    final theme = Theme.of(context);
    final extensions = _extensionHintText();
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(
            Icons.info_outline,
            size: 16,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              extensions.isEmpty
                  ? '点选一个文件，再按底部「选择文件」'.tl
                  : '只显示$extensions 文件；点选一个，再按底部「选择文件」'.tl,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBar() {
    return TextField(
      controller: _searchController,
      decoration: InputDecoration(
        hintText: '过滤文件/目录...'.tl,
        prefixIcon: const Icon(Icons.search, size: 20),
        suffixIcon: _searchController.text.isNotEmpty
            ? IconButton(
                tooltip: '清空'.tl,
                onPressed: _searchController.clear,
                icon: const Icon(Icons.clear, size: 18),
              )
            : null,
        filled: true,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        contentPadding: const EdgeInsets.symmetric(vertical: 8),
      ),
    );
  }

  Widget _buildLegacyStorageHint(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(
            Icons.info_outline,
            size: 16,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Android ${widget.androidSdkInt}：共享存储走兼容模式（legacy）。'
                      'Android/data 等受限目录需要 Shizuku 或 Root。'
                  .tl,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildShizukuFuseLimitHint(BuildContext context) {
    final theme = Theme.of(context);
    final hintText =
        'Shizuku 模式下 Android/data 受 FUSE 限制，可能少 1-2 项；完整结果需要 Root'.tl;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: _showShizukuFuseLimitDialog,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Icon(
                  Icons.info_outline,
                  size: 18,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    hintText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  Icons.chevron_right,
                  size: 18,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showShizukuFuseLimitDialog() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Shizuku 模式下 Android/data 显示上限'.tl),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('当前模式：仅 Shizuku 授权（uid=2000 shell）。'.tl),
              const SizedBox(height: 12),
              Text(
                '/storage/emulated/0/Android/data 在 MIUI FUSE 下被过滤，dirent 与 java.io.File.listFiles() 都拿不到完整列表。'
                    .tl,
              ),
              const SizedBox(height: 12),
              Text(
                '已通过 IPackageManager.getInstalledPackages 与 dirent 做并集回退，能补回绝大多数包名目录。'
                    .tl,
              ),
              const SizedBox(height: 12),
              Text(
                '剩余 1-2 项通常是：getInstalledPackages 不会返回的孤儿包目录，以及 Android/data/.nomedia 这类非包名顶层文件。'
                    .tl,
              ),
              const SizedBox(height: 12),
              Text(
                '要拿到完整结果，需要切换到 Root 模式。Root 模式与普通 manageAllFiles 模式不会出现本提示。'.tl,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('关闭'.tl),
          ),
          TextButton(
            onPressed: () async {
              final prefs = await SharedPreferences.getInstance();
              await prefs.setBool(_shizukuFuseHintPrefsKey, true);
              if (!mounted) {
                return;
              }
              setState(() => _shizukuFuseHintDismissed = true);
              if (dialogContext.mounted) {
                Navigator.of(dialogContext).pop();
              }
            },
            child: Text('不再提示'.tl),
          ),
        ],
      ),
    );
  }

  Widget _buildHorizontalPathChips({
    required List<_DirectoryQuickPath> items,
    bool useModeIcon = false,
  }) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            ActionChip(
              avatar: Icon(
                useModeIcon && i == 0 ? _browseModeIcon : Icons.bolt,
                size: 16,
              ),
              label: Text(
                items[i].label,
                style: const TextStyle(fontSize: 11),
              ),
              onPressed: () => _setCurrentPathWithMode(
                items[i].path,
                preferredMode: items[i].browseMode,
              ),
              visualDensity: VisualDensity.compact,
            ),
            if (i != items.length - 1) const SizedBox(width: 6),
          ],
        ],
      ),
    );
  }

  Widget _buildQuickPaths() {
    return _buildHorizontalPathChips(
      items: _quickPaths,
      useModeIcon: true,
    );
  }

  /// 预设路径是否在当前能力下可用。
  ///
  /// `/data*` 只有 Root 能读；`Android/data*` 需要 Shizuku 或 Root。把它们
  /// 在无对应能力时隐藏，避免点击后静默降级到 manageAllFiles 再抛裸异常。
  bool _isPresetPathAvailable(String path) {
    if (_isAndroidDataLikePath(path)) {
      return widget.allowShizuku || widget.allowRoot;
    }
    if (_requiresPrivilegedDirectoryAccess(path)) {
      return widget.allowRoot;
    }
    return true;
  }

  Widget _buildExpandedPresetRoots() {
    return Align(
      alignment: Alignment.centerLeft,
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final path in _androidPresetRoots.where(_isPresetPathAvailable))
            ActionChip(
              label: Text(
                path,
                style: const TextStyle(fontSize: 11),
              ),
              onPressed: () => _setCurrentPathWithMode(path),
              visualDensity: VisualDensity.compact,
            ),
        ],
      ),
    );
  }

  Widget _buildPresetRoots() {
    return AnimatedCrossFade(
      duration: const Duration(milliseconds: 180),
      crossFadeState: _showPresetRoots
          ? CrossFadeState.showFirst
          : CrossFadeState.showSecond,
      firstChild: Padding(
        padding: const EdgeInsets.only(top: 6),
        child: _buildExpandedPresetRoots(),
      ),
      secondChild: const SizedBox.shrink(),
    );
  }

  Widget _buildEntryTile(
    BuildContext context, {
    required IconData icon,
    required Color backgroundColor,
    required Color foregroundColor,
    required String title,
    required String subtitle,
    required bool tappable,
    Widget? titleTrailing,
    VoidCallback? onTap,
    IconData? trailingIcon,
  }) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Material(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: tappable ? onTap : null,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: backgroundColor,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Icon(icon, color: foregroundColor),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      LayoutBuilder(
                        builder: (context, constraints) {
                          return Wrap(
                            spacing: 8,
                            runSpacing: 2,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: titleTrailing == null
                                      ? constraints.maxWidth
                                      : constraints.maxWidth * 0.52,
                                ),
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              if (titleTrailing != null)
                                DefaultTextStyle.merge(
                                  style: theme.textTheme.bodySmall?.copyWith(
                                        color:
                                            theme.colorScheme.onSurfaceVariant,
                                      ) ??
                                      const TextStyle(),
                                  child: titleTrailing,
                                ),
                            ],
                          );
                        },
                      ),
                      const SizedBox(height: 4),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(
                  // 可点 ≠ 是目录：pickFile 下“可点的文件”只表示可选中，
                  // 用对勾/圆圈表达，别给成“进入下一层”的箭头误导用户。
                  trailingIcon ??
                      (tappable
                          ? Icons.chevron_right
                          : Icons.insert_drive_file_outlined),
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildErrorState(BuildContext context) {
    return DirectoryReadErrorCard(
      message: _permissionDenied
          ? '没有权限或该目录不允许访问；请按下方按钮授权后重试'
          : '无法读取该目录；请确认目录存在且当前应用可访问',
      permissionDenied: _permissionDenied,
      mode: _errorMode,
      rawError: _errorText,
      onRefresh: _loadCurrentPath,
      onGrantAccess: _permissionDenied ? _handleGrantAccess : null,
    );
  }

  Widget _buildEmptyState() {
    final hasFilter = _searchKeyword.isNotEmpty;
    final text = hasFilter
        ? '当前目录下没有匹配的文件/目录'.tl
        // pickFile 下“看不见文件”有两个成因：目录真的空，还是被扩展名过滤光了。
        // 必须说清楚只显示哪类文件，否则用户会以为目录里什么都没有。
        : _isPickFileMode
            ? _extensionHintText().isEmpty
                ? '当前目录下没有可选的文件'.tl
                : '当前目录下没有可选的 ${_extensionHintText()} 文件'.tl
            : '当前目录下没有可显示的文件/目录'.tl;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(text, textAlign: TextAlign.center),
      ),
    );
  }

  /// pickFile 的扩展名提示（`.picadata`），未过滤时为空串。
  String _extensionHintText() {
    final extensions = widget.fileExtensions
            ?.map((ext) => ext.trim().toLowerCase())
            .where((ext) => ext.isNotEmpty)
            .map((ext) => '.${ext.startsWith('.') ? ext.substring(1) : ext}')
            .toList(growable: false) ??
        const <String>[];
    return extensions.join(' / ');
  }

  String? _currentPathCountsText() {
    if (_loading || _errorText != null) {
      return null;
    }
    final directoryCount = _children.where((entry) => entry.isDirectory).length;
    if (_isPickFileMode) {
      // 计“能选的文件”，不是“全部文件”：否则用户看到“12 个文件”却只列出 1 个。
      final fileCount =
          _children.where((entry) => _fileMatchesFilter(entry.name)).length;
      final filtered = widget.fileExtensions != null &&
          widget.fileExtensions!.isNotEmpty &&
          fileCount != _children.length - directoryCount;
      return filtered
          ? '$directoryCount 个文件夹 · $fileCount 个可选文件'
          : '$directoryCount 个文件夹 · $fileCount 个文件';
    }
    final fileCount = _children.length - directoryCount;
    return '$directoryCount 个文件夹 · $fileCount 个文件';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final parentPath = directoryBrowserParentFor(
      _currentPath,
      allowAboveSharedRoot: _allowAboveSharedRoot,
      root: widget.sharedStorageRoot,
      appPrivateRoot: _appPrivateRoot,
    );
    final countsText = _currentPathCountsText();
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _loadCurrentPath,
            tooltip: '刷新'.tl,
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final headerMaxHeight = constraints.maxHeight.isFinite
              ? _headerMaxHeightFor(constraints.maxHeight)
              : double.infinity;
          return Column(
            children: [
              ConstrainedBox(
                // 正常高度下 maxHeight 不生效，SingleChildScrollView 收缩到
                // 内容高度，竖屏布局与视觉保持不变；高度不足时头部被限制在
                // headerMaxHeight 内自行滚动，剩下的空间留给下面的列表。
                constraints: BoxConstraints(maxHeight: headerMaxHeight),
                child: SingleChildScrollView(
                  key: _headerKey,
                  primary: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _buildBreadcrumbBar(context),
                      if (_isPickFileMode) _buildPickFileHint(context),
                      if (widget.androidSdkInt > 0 &&
                          widget.androidSdkInt < 30 &&
                          _browseMode ==
                              _AndroidDirectoryBrowseMode.manageAllFiles)
                        _buildLegacyStorageHint(context),
                      if (_browseMode == _AndroidDirectoryBrowseMode.shizuku &&
                          _isAndroidDataRootPath(_currentPath) &&
                          !_shizukuFuseHintDismissed)
                        _buildShizukuFuseLimitHint(context),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                        child: _buildSearchBar(),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 6),
                        child: Column(
                          children: [
                            _buildQuickPaths(),
                            _buildPresetRoots(),
                            const SizedBox(height: 6),
                            DirectoryBrowserActionRow(
                              showPresetRoots: _showPresetRoots,
                              actionsEnabled: !_loading,
                              onTogglePresetRoots: () {
                                setState(() {
                                  _showPresetRoots = !_showPresetRoots;
                                });
                              },
                              onCreateFolder: _showCreateFolderDialog,
                              onSelectCurrentFolder: _isPickFileMode
                                  ? _confirmSelectedFile
                                  : () =>
                                      Navigator.of(context).pop(_currentPath),
                              selectButtonLabel: _isPickFileMode
                                  ? '选择文件'.tl
                                  : null,
                              selectButtonTooltip: _isPickFileMode
                                  ? '选择已选中的文件'.tl
                                  : null,
                              selectButtonIcon: _isPickFileMode
                                  ? Icons.file_open_outlined
                                  : null,
                              selectButtonEnabled: _isPickFileMode
                                  ? !_loading && _selectedFilePath != null
                                  : null,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 4),
                      if (parentPath != null)
                        _buildEntryTile(
                          context,
                          icon: Icons.arrow_upward,
                          backgroundColor: theme.colorScheme.tertiaryContainer,
                          foregroundColor:
                              theme.colorScheme.onTertiaryContainer,
                          title: '上一层'.tl,
                          subtitle: parentPath,
                          tappable: true,
                          titleTrailing: countsText == null
                              ? null
                              : Text(
                                  countsText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                          onTap: _openParent,
                        ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _errorText != null
                        ? SingleChildScrollView(
                            child: _buildErrorState(context))
                        : _filteredChildren.isEmpty
                            ? _buildEmptyState()
                            : SmoothScrollProvider(
                                builder: (context, controller, physics) =>
                                    ListView.builder(
                                  controller: controller,
                                  keyboardDismissBehavior:
                                      ScrollViewKeyboardDismissBehavior.onDrag,
                                  physics: physics,
                                  cacheExtent: 480,
                                  itemCount: _filteredChildren.length,
                                  itemBuilder: (context, index) {
                                    final entry = _filteredChildren[index];
                                    final isSelected =
                                        _isPickFileMode &&
                                            _selectedFilePath == entry.path;
                                    final tappable = _entryTappable(entry);
                                    return _buildEntryTile(
                                      context,
                                      icon: entry.isDirectory
                                          ? Icons.folder_outlined
                                          : Icons.insert_drive_file_outlined,
                                      backgroundColor: isSelected
                                          ? theme.colorScheme.primary
                                          : entry.isDirectory
                                              ? theme
                                                  .colorScheme.primaryContainer
                                              : theme.colorScheme
                                                  .secondaryContainer,
                                      foregroundColor: isSelected
                                          ? theme.colorScheme.onPrimary
                                          : entry.isDirectory
                                              ? theme.colorScheme.primary
                                              : theme
                                                  .colorScheme
                                                  .onSecondaryContainer,
                                      title: entry.name,
                                      subtitle: isSelected
                                          ? '已选中：${entry.path}'.tl
                                          : entry.path,
                                      tappable: tappable,
                                      titleTrailing: isSelected
                                          ? Icon(
                                              Icons.check_circle,
                                              size: 16,
                                              // 选中行的背景已是 primary，勾必须用
                                              // onPrimary 才看得见（继承的默认色是
                                              // onSurfaceVariant，会糊在深色底上）。
                                              color: theme
                                                  .colorScheme.onPrimary,
                                            )
                                          : null,
                                      onTap: () => _openEntry(entry),
                                      // pickFile 下可选文件是“选中”而非“进入”，
                                      // 尾部图标别用箭头；未选中用空心圆提示可点。
                                      trailingIcon: entry.isDirectory
                                          ? null
                                          : isSelected
                                              ? Icons.check_circle
                                              : _fileMatchesFilter(entry.name)
                                                  ? Icons
                                                      .radio_button_unchecked
                                                  : null,
                                    );
                                  },
                                ),
                              ),
              ),
            ],
          );
        },
      ),
    );
  }
}
