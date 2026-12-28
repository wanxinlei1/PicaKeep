/// 用户数据备份 / 导入的 SQLite 原语。
///
/// 这一层只做两件事，且都**只依赖既有 `sqlite3` 依赖**，不依赖应用业务状态：
///
/// 1. [createSqliteConsistentSnapshot]：把**活动库**变成一份自洽的独立快照文件。
/// 2. [mergeSqliteDatabase]：把包内库**在单个事务里**合并进目标库。
///
/// ## 为什么不能"读文件字节"当备份（本文件存在的理由）
///
/// `local_favorite.db` / `history.db` / `cookies.db` 在应用运行期间是**活动库**：
/// 可能处于 WAL 模式，已提交但尚未 checkpoint 的页只在 `-wal` 里；也可能正被
/// 另一连接写。直接 `readAsBytes()` 会漏掉 WAL 内容，甚至在写入过程中读到撕裂的
/// 页。所以导出必须走 SQLite 自己的读事务，得到"某一时刻已提交"的一致视图，
/// 而不是裸拷字节。
///
/// 首选 `VACUUM INTO`：一条语句、在源库读事务内完成、产物是**压实后的单文件且
/// 不带 -wal**，对大库也比逐页 backup 快得多。它不可用时退回
/// `Database.backup`（底层 `sqlite3_backup_*`），同样是读事务一致视图。
///
/// ## 明确失败的语义（不要在这里做"宽容降级"）
///
/// 备份库不是 SQLite、被锁、IO 出错，都必须**明确失败并保留原库**：把损坏或不一致
/// 的库当成"一致快照"打进备份包，等于让用户在恢复时才发现数据早已不完整。
/// 本文件因此**没有** "非 SQLite → 直接拷字节" 的降级分支。
/// 唯一例外是 0 字节文件：它没有任何已提交内容可失去，语义上等价于空库，
/// 按空库快照处理（见 [SqliteSnapshotMode.emptyDatabase]）。
///
/// ## 为什么不在这里开 isolate
///
/// `package:sqlite3` 的动态库解析状态是**每个 isolate 各自一份**；测试环境里由
/// `open.overrideFor` 注入的库路径无法自动带进 `Isolate.run`，worker 里会因找不到
/// 库而失败。所以本层只在当前 isolate 内工作，改用"单事务内分批让出事件循环"
/// 避免整段冻结界面（见 [mergeSqliteDatabase] 的 `batchSize`）。
/// 真正适合 worker 的是 zip 编解码与目录扫描（纯 Dart），由上层负责。
///
/// ## 临时输入的所有权与清理重试（为什么不"直接删未知文件"）
///
/// 需要落盘的临时输入只有两个**固定槽**（见 [sqliteTempInputPath]）：
/// `<target>.__picakeep_import__`（[mergeSqliteDatabases] 的来源副本）与
/// `<destination>.staging`（[writeVerifiedSqliteDatabase] 的发布前 staging）。
/// 固定槽意味着"上一次 finally 删除失败"不能把同一 op 永久卡死，也不能靠
/// "字节和这次一样"来认领——下一次导入的是**不同包**，字节必然不同，那样残留就
/// 会永久阻断后续导入。所以本层为每次落盘写一份**与 payload 无关**的所有权
/// sidecar（[sqliteTempInputOwnerPath]）：
///
/// - sidecar 内容是 `kind`/`role`/`slot`（固定槽绝对路径）/`payload_sha256`，
///   固定文件名、固定目录、只描述**这一个固定槽**；不含 op 阶段，也不含导入意图。
/// - 写入顺序：先写 `<槽>.wip` 并 `flush`，再写 sidecar 的 `.wip` 并 `flush`，
///   `rename` 成 `<槽>.owner`，最后 `rename` 槽的 `.wip` → 固定槽。**先有 owner、
///   后有 payload**：任何时刻固定槽存在就一定已有 owner 描述它；反向中断只会留下
///   没有 payload 的 owner（下次按"payload 缺失"回收）。两个 rename 都不跨目录，
///   失败窗口里最多是 `.wip` 残留，重试可证明。
/// - 认领条件（[_claimOwnedSqliteInput]）：sidecar 合法、`role`/`slot` 与本调用
///   一致、且固定槽主文件摘要 == `payload_sha256`，才认自有并清理；owner 缺失、
///   内容不符、摘要不符、外来同名一律**拒绝且不删**（只删本层独占命名的
///   `.wip`）。0 字节文件**不再**被当成自有（空文件也可能是别人的占位）。
/// - 清理失败时 sidecar **必须留下**：它和固定槽是同一个 op 的凭据，删掉它就
///   再也无法证明归属。[SqliteInputCleanupException] 因此带 `role`/`basePath`，
///   调用方可用 [discardOwnedSqliteTempInput] 只收尾、不重放业务。
/// - 生产回收入口：[recoverOwnedSqliteTempInputs] 在不接触任何目标库的前提下
///   清掉两个固定槽里**可验证为自有**的残留；T 的导入在预检阶段调用它（见
///   `UserDataTransfer.import`），所以"提交后清理失败、下一包字节不同"也能继续。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'local_favorite_group_models.dart' show asciiLowerFavoriteGroupName;

/// SQLite 文件头（前 15 字节 ASCII + 1 字节 0）。
const String _kSqliteHeader = 'SQLite format 3';

/// 单批搬运的行数上限：限制一次同步阻塞的时长，同时避免批量开销淹没吞吐。
const int kSqliteMergeDefaultBatchSize = 2000;

/// 快照 / 合并失败时抛出的可读错误。
///
/// 调用方（`UserDataTransfer`）据此区分"可以拒绝并提示重试"与"包本身坏了"。
class UserDataSqliteException implements Exception {
  UserDataSqliteException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() =>
      'UserDataSqliteException: $message${cause == null ? '' : '（$cause）'}';
}

/// 文件存在但**不是** SQLite 库。
///
/// 不降级为字节拷贝：损坏/异种文件不能冒充一致快照。
class SqliteNotADatabaseException extends UserDataSqliteException {
  SqliteNotADatabaseException([this.path])
      : super('不是有效的 SQLite 数据库${path == null ? '' : '：$path'}');

  final String? path;
}

/// 临时 SQLite 输入的固定角色。
///
/// 角色只决定固定槽路径（[sqliteTempInputPath]），不记录任何导入阶段；"仅收尾"
/// 需要按同一角色找回上一次的残留。
enum SqliteTempInputRole {
  /// [mergeSqliteDatabases] 落盘的不可变来源副本。
  mergeSource,

  /// [writeVerifiedSqliteDatabase] 发布前校验用的 staging。
  verifiedStaging,
}

/// scratch 后缀：落盘时先写 `<固定槽>.wip`，完整 flush 后才 rename 到固定槽。
const String kSqliteTempInputScratchSuffix = '.wip';

/// 所有权 sidecar 后缀：`<固定槽>.owner`，与固定槽同目录、同 basename。
///
/// 内容是本次落盘的固定描述（[SqliteTempInputOwnership]），**不含** payload 本身，
/// 也不含导入阶段；它只回答"这个固定槽是不是本层写的、写的是哪份字节"。
const String kSqliteTempInputOwnerSuffix = '.owner';

/// [SqliteTempInputRole] 对应的固定槽路径。
String sqliteTempInputPath(SqliteTempInputRole role, String basePath) {
  switch (role) {
    case SqliteTempInputRole.mergeSource:
      return '$basePath.__picakeep_import__';
    case SqliteTempInputRole.verifiedStaging:
      return '$basePath.staging';
  }
}

/// 固定槽的**所有权证据路径**（与固定槽同目录、同 basename，仅后缀不同）。
String sqliteTempInputOwnerPath(SqliteTempInputRole role, String basePath) =>
    '${sqliteTempInputPath(role, basePath)}$kSqliteTempInputOwnerSuffix';

// ── 固定槽的进程级串行互斥 ────────────────────────────────────────────────────
//
// 固定槽是**进程内共享的物理位置**，而"判定归属 → 删旧残留 → 写新 owner → 发布
// payload → 收尾"是一条多步序列。两个导入并发时，A 的预检完全可能落在 B 的
// "owner 已发布、payload 还没 rename"这个窗口里：A 看到合法 owner + 没有 payload
// → 判定可回收 → 删掉 B 的证据 → B 的 rename 失败，且残留变成无 owner 的永久
// blocked。这不是重试能修的状态错误，是**缺互斥**。
//
// 因此所有会碰固定槽的入口（预检回收、认领、写入、收尾、只收尾 discard）共享
// 同一把进程级锁。槽路径含目标库名，理论上可以按 canonical target 分锁，但两个
// 槽（`__picakeep_import__` / `.staging`）之间也会互相穿插，全局单锁最简单且没有
// 跨槽竞态，代价只是"串行导入"——本就该是串行的。
//
// **可重入**：`UserDataTransfer.import` 持锁期间会调用预检 `recoverOwnedSqliteTempInputs`
// 以及后续写/合并，若内部再次等待同一把锁就会自死锁。用 Zone 标记表示"本执行流
// 已持锁"，重入时直接执行；标记只随当前 Zone 传播，不会让别的 isolate/并发任务
// 误以为它持锁。
final _OwnedSlotMutex _ownedSlotMutex = _OwnedSlotMutex();
final Object _ownedSlotLockToken = Object();

bool get _ownsOwnedSlotLock => Zone.current[_ownedSlotLockToken] == true;

/// 在固定槽互斥锁内执行 [action]；已持锁时直接执行（可重入，避免自死锁）。
Future<T> _withOwnedSlotLock<T>(Future<T> Function() action) {
  if (_ownsOwnedSlotLock) return action();
  return _ownedSlotMutex.run(() => runZoned(action, zoneValues: {
        _ownedSlotLockToken: true,
      }));
}

/// 在固定槽互斥锁内执行整个导入窗口（公开入口，供 `UserDataTransfer.import` 使用）。
///
/// 单独锁住"预检"或"合并"都不够：两个导入并发时，A 的预检可能正落在 B 的
/// "owner 已发布、payload 未 rename"窗口里，于是 A 把 B 的证据当残留删掉，B 的
/// rename 随即失败，并留下**没有 owner、永远无法证明归属**的 blocked 槽。要在
/// 结构上排除这种交错，就必须让"预检 + 全部写入/合并/收尾"处于同一个互斥窗口。
///
/// 可重入：窗口内部调用 [recoverOwnedSqliteTempInputs]、[mergeSqliteDatabases]、
/// [writeVerifiedSqliteDatabase]、[discardOwnedSqliteTempInput] 都不会再次等待。
Future<T> runWithOwnedSqliteInputLock<T>(Future<T> Function() action) =>
    _withOwnedSlotLock(action);

/// 极简 FIFO 互斥锁：无第三方依赖，按到达顺序放行。
class _OwnedSlotMutex {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final previous = _tail;
    final completer = Completer<void>();
    _tail = completer.future;
    return previous.then((_) => action()).whenComplete(completer.complete);
  }
}

/// 一个固定槽的所有权证据（sidecar 文件的内容）。
///
/// 字段刻意最少：只够回答"哪个角色、哪个槽、针对哪个目标库、哪份字节"，
/// 从而**不依赖本次 payload 是否与上次相同**（下一次导入的是另一个包，字节必然
/// 不同）。
///
/// **有意不记 op_id**：`op_id` 是上层 durable 导入的身份，而本层要解决的正是
/// "上一次导入（另一个 op、另一份字节）留下的残留"——把 op 写进证据会让下一次
/// 导入因 op 不同而无法认领，等于把缺陷换个地方重演。op 与阶段仍归上层 journal。
class SqliteTempInputOwnership {
  const SqliteTempInputOwnership({
    required this.role,
    required this.slotPath,
    required this.targetPath,
    required this.payloadSha256,
  });

  /// sidecar 的格式标记；不匹配即视为外来文件。
  static const String kind = 'picakeep_sqlite_temp_input_owner';
  static const int version = 1;

  final SqliteTempInputRole role;

  /// 固定槽的规范化绝对路径（`slot` 字段），必须与请求的槽逐字相同。
  final String slotPath;

  /// 本次落盘服务的目标库路径（`target` 字段），与请求的 basePath 比对。
  final String targetPath;

  /// 本次写入字节的 sha256（小写十六进制）；认领时与槽主文件摘要比对。
  final String payloadSha256;

  bool get isWellFormed =>
      RegExp(r'^[a-f0-9]{64}$').hasMatch(payloadSha256) &&
      slotPath.isNotEmpty &&
      targetPath.isNotEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
        'kind': kind,
        'version': version,
        'role': role.name,
        'slot': slotPath,
        'target': targetPath,
        'payload_sha256': payloadSha256,
      };

  /// 解析并严格校验；任何字段缺失/类型不符/未知版本都返回 null（调用方按
  /// "证据不合法"处理，不猜）。
  static SqliteTempInputOwnership? tryDecode(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    if (decoded['kind'] != kind) return null;
    if (decoded['version'] != version) return null;
    final rawRole = decoded['role'];
    final slot = decoded['slot'];
    final target = decoded['target'];
    final digest = decoded['payload_sha256'];
    if (rawRole is! String ||
        slot is! String ||
        target is! String ||
        digest is! String) {
      return null;
    }
    SqliteTempInputRole? role;
    for (final candidate in SqliteTempInputRole.values) {
      if (candidate.name == rawRole) role = candidate;
    }
    if (role == null) return null;
    final ownership = SqliteTempInputOwnership(
      role: role,
      slotPath: slot,
      targetPath: target,
      payloadSha256: digest,
    );
    return ownership.isWellFormed ? ownership : null;
  }
}

/// 临时输入清理失败。
///
/// [committed] 表示业务结果是否已经确定：
/// - `true`：合并已 `COMMIT`、或目标库已发布（[writeVerifiedSqliteDatabase]）。
///   清理失败**不撤销**业务结果，调用方应报成功并重试清理；可用
///   [discardOwnedSqliteTempInput] 只收尾，不重放业务。此时**所有权 sidecar
///   必须保留**，它是唯一还能证明"这个固定槽是本次写的"的证据。
/// - `false`：本次没有产生业务效果，可整体重试。
class SqliteInputCleanupException extends UserDataSqliteException {
  SqliteInputCleanupException(
    super.message, {
    super.cause,
    required this.path,
    required this.committed,
    this.role,
    this.basePath,
  });

  /// 固定槽路径（[sqliteTempInputPath] 的结果），用于定位与"仅收尾"。
  final String path;

  /// 业务结果是否已确定；见类注释。
  final bool committed;

  /// 固定槽角色与基路径；非空时可直接交给 [discardOwnedSqliteTempInput]。
  final SqliteTempInputRole? role;
  final String? basePath;
}

/// 快照由哪条路径生成，供日志与测试断言使用。
enum SqliteSnapshotMode {
  /// `VACUUM INTO`：单语句、已有事务保证、产物压实且无伴生文件。
  vacuumInto,

  /// `sqlite3_backup_*`：`VACUUM INTO` 不可用时的等价退路。
  backupApi,

  /// 源文件是 0 字节（没有任何已提交内容）：产出一份合法的空库。
  emptyDatabase,
}

/// [createSqliteConsistentSnapshot] 的结果。
class SqliteSnapshotResult {
  const SqliteSnapshotResult({
    required this.path,
    required this.byteLength,
    required this.mode,
  });

  final String path;
  final int byteLength;
  final SqliteSnapshotMode mode;
}

/// 判断 [path] 是否是一份 SQLite 库（只看头部，不打开数据库）。
///
/// 不用 `sqlite3.open` 探测：打开会触碰磁盘、可能在 WAL 恢复时写文件，而我们只是
/// 想知道"要不要走一致快照"。不存在、0 字节、短文件一律返回 false。
Future<bool> isSqliteDatabaseFile(String path) async {
  final file = File(path);
  if (!await file.exists()) return false;
  if (await file.length() < _kSqliteHeader.length) return false;
  RandomAccessFile? handle;
  try {
    handle = await file.open();
    final header = await handle.read(_kSqliteHeader.length);
    if (header.length < _kSqliteHeader.length) return false;
    return _decodeHeader(header) == _kSqliteHeader;
  } catch (_) {
    return false;
  } finally {
    try {
      await handle?.close();
    } catch (_) {}
  }
}

/// 生成 [sourcePath] 的一致性快照，写到 [destinationPath]。
///
/// **调用约定**
/// - 源文件必须已存在；否则抛 [UserDataSqliteException]。
/// - [destinationPath] 会被覆盖（含残留的 `-wal`/`-shm`/`-journal`）。
/// - 返回后 [destinationPath] 是一份**可独立打开**的单文件库，不带伴生文件；
///   调用方拿到它就可以释放协调锁，再在 worker 里打包。
///
/// **失败语义**
/// - 源文件非 SQLite：抛 [SqliteNotADatabaseException]（**不**做字节拷贝降级）。
/// - 库忙 / 被锁：按 [maxAttempts] 短暂退避重试，仍失败则抛
///   [UserDataSqliteException]；调用方应拒绝导出，而不是产出半份备份。
/// - 其它 SQLite 错误：同样明确失败。
///
/// `busy_timeout` 只解决毫秒级竞争；真正的长事务冲突必须在有限次重试后明确失败，
/// 不能用"多等一会儿"或"退回裸拷贝"掩盖。
Future<SqliteSnapshotResult> createSqliteConsistentSnapshot({
  required String sourcePath,
  required String destinationPath,
  int maxAttempts = 4,
  bool verify = true,
}) async {
  final source = File(sourcePath);
  if (!await source.exists()) {
    throw UserDataSqliteException('备份源文件不存在：$sourcePath');
  }
  if (await source.length() == 0) {
    await _prepareDestination(destinationPath);
    final empty = sqlite3.open(destinationPath);
    try {
      empty.execute('PRAGMA journal_mode = DELETE');
      empty.execute('CREATE TABLE IF NOT EXISTS __picakeep_empty__ (id int)');
      empty.execute('DROP TABLE __picakeep_empty__');
    } finally {
      empty.dispose();
    }
    return SqliteSnapshotResult(
      path: destinationPath,
      byteLength: await _measure(destinationPath, verify: verify),
      mode: SqliteSnapshotMode.emptyDatabase,
    );
  }
  if (!await isSqliteDatabaseFile(sourcePath)) {
    throw SqliteNotADatabaseException(sourcePath);
  }

  final attempts = maxAttempts < 1 ? 1 : maxAttempts;
  Object? lastError;
  var busyOnly = true;

  // 首选 `VACUUM INTO`。
  for (var attempt = 0; attempt < attempts; attempt++) {
    await _prepareDestination(destinationPath);
    Database? from;
    try {
      from = sqlite3.open(sourcePath);
      from.execute('PRAGMA busy_timeout = 3000');
      from.execute('VACUUM INTO ${_sqlLiteral(destinationPath)}');
      return SqliteSnapshotResult(
        path: destinationPath,
        byteLength: await _measure(destinationPath, verify: verify),
        mode: SqliteSnapshotMode.vacuumInto,
      );
    } on SqliteException catch (error) {
      lastError = error;
      if (_isNotADatabase(error)) {
        throw SqliteNotADatabaseException(sourcePath);
      }
      if (!_isBusy(error)) {
        busyOnly = false;
        break;
      }
      await Future<void>.delayed(Duration(milliseconds: 40 * (attempt + 1)));
    } finally {
      from?.dispose();
    }
  }

  // 退路：标准备份 API。同样基于源库读事务，仍是一致快照。
  for (var attempt = 0; attempt < attempts; attempt++) {
    await _prepareDestination(destinationPath);
    Database? from;
    Database? to;
    try {
      // 读 + 备份不写源库内容；但 WAL 库的共享内存映射在只读打开时仍可能申请写
      // 权限，故按可读写方式打开（不新建）。源库内容不变。
      from = sqlite3.open(sourcePath);
      from.execute('PRAGMA busy_timeout = 3000');
      to = sqlite3.open(destinationPath);
      to.execute('PRAGMA journal_mode = DELETE');
      to.execute('PRAGMA busy_timeout = 3000');
      await from.backup(to).drain<void>();
      return SqliteSnapshotResult(
        path: destinationPath,
        byteLength: await _measure(destinationPath, verify: verify),
        mode: SqliteSnapshotMode.backupApi,
      );
    } on SqliteException catch (error) {
      lastError = error;
      if (_isNotADatabase(error)) {
        throw SqliteNotADatabaseException(sourcePath);
      }
      if (!_isBusy(error)) {
        throw UserDataSqliteException(
          '无法为备份生成 SQLite 一致快照：$sourcePath',
          cause: error,
        );
      }
      await Future<void>.delayed(Duration(milliseconds: 40 * (attempt + 1)));
    } finally {
      to?.dispose();
      from?.dispose();
    }
  }

  await _deleteQuietly(destinationPath);
  throw UserDataSqliteException(
    busyOnly
        ? '无法为备份生成 SQLite 一致快照（数据库正被占用，请稍后重试）：$sourcePath'
        : '无法为备份生成 SQLite 一致快照：$sourcePath',
    cause: lastError,
  );
}

/// 把包内库字节**校验后**落到一个尚不存在的目标位置。
///
/// 用于"目标为空、直接写入"这条路径：仍然要证明包内字节确实是可打开的 SQLite 库，
/// 否则"写成功"就成了把损坏包伪装成导入成功。
///
/// 写入顺序：先写同目录 scratch → `flush` → 写 owner sidecar → `rename` 到固定
/// staging 槽 → 打开并 `quick_check` → 再 `rename` 到目标。失败时目标位置保持
/// "不存在"，不会留下半份或损坏的库。
///
/// 固定槽里已有内容时只有**所有权 sidecar 可验证为本次/上次自有**才会回收重写；
/// 外来同名文件明确拒绝且不删（见 [SqliteTempInputOwnership]）。
///
/// 目标已发布但 staging 清理失败时抛 [SqliteInputCleanupException]
/// （`committed == true`）：业务结果**已确定**，不要因为清理失败改判失败，也不要
/// 重放写入；用 [discardOwnedSqliteTempInput] 只收尾，owner 证据会保留到清理成功。
Future<void> writeVerifiedSqliteDatabase({
  required String destinationPath,
  required Uint8List bytes,
  Future<void> Function(String path, String point)? debugIoHook,
}) {
  if (bytes.isEmpty) {
    return Future<void>.error(
      UserDataSqliteException('包内数据库为空：$destinationPath'),
    );
  }
  // 认领 → 写入 → 发布 → 收尾是连续窗口，必须与其它固定槽使用者互斥。
  return _withOwnedSlotLock(
    () => _writeVerifiedSqliteDatabaseLocked(
      destinationPath: destinationPath,
      bytes: bytes,
      debugIoHook: debugIoHook,
    ),
  );
}

Future<void> _writeVerifiedSqliteDatabaseLocked({
  required String destinationPath,
  required Uint8List bytes,
  Future<void> Function(String path, String point)? debugIoHook,
}) async {
  await File(destinationPath).parent.create(recursive: true);
  const role = SqliteTempInputRole.verifiedStaging;
  final staging = sqliteTempInputPath(role, destinationPath);
  final ownsFixedSlot = await _claimOwnedSqliteInput(
    role: role,
    basePath: destinationPath,
    debugIoHook: debugIoHook,
  );
  var published = false;
  Object? originalError;
  // 走 nonce 旁路时记录**实际创建成功**的那个一次性文件；`null` 表示本次没有
  // nonce 文件需要清理。绝不能先塞 `staging` 占位：`_writeNonceSqliteInput` 抛错
  // 时赋值不会发生，若占位值是固定槽路径，finally 就会把刚判定为 unreadable、
  // 本该原样保留的残留删掉——既失败又丢证据。
  String? noncePath;
  try {
    // 固定槽被 unreadable 残留占着时改走一次性 nonce 文件：业务必须能做完，
    // 而那份残留既不能删也不能覆盖。
    final String stagingPath;
    if (ownsFixedSlot) {
      await _writeSqliteInput(
          role, destinationPath, staging, bytes, debugIoHook);
      stagingPath = staging;
    } else {
      stagingPath = noncePath = await _writeNonceSqliteInput(
          role, destinationPath, bytes, debugIoHook);
    }
    Database? check;
    try {
      check = sqlite3.open(stagingPath);
      check.execute('PRAGMA busy_timeout = 3000');
      final result = check.select('PRAGMA quick_check');
      final value = result.isEmpty
          ? ''
          : (result.first.values.first?.toString() ?? '').toLowerCase();
      if (value != 'ok') {
        throw UserDataSqliteException('包内数据库校验未通过：$value');
      }
    } on SqliteException catch (error) {
      if (_isNotADatabase(error)) {
        throw SqliteNotADatabaseException(destinationPath);
      }
      throw UserDataSqliteException('包内数据库无法打开：$destinationPath', cause: error);
    } finally {
      check?.dispose();
    }
    // 目标位置若残留伴生文件，会让新库套上旧 WAL。
    for (final suffix in const <String>['-journal', '-wal', '-shm']) {
      await _deleteQuietly('$destinationPath$suffix');
    }
    await debugIoHook?.call(stagingPath, 'beforePublish');
    await File(stagingPath).rename(destinationPath);
    published = true;
  } catch (error) {
    originalError = error;
    rethrow;
  } finally {
    if (ownsFixedSlot) {
      await _cleanupOwnedSqliteInput(
        staging,
        originalError: originalError,
        // 发布后清理失败只代表收尾未完成，不能把已落地的新库改判失败。
        committed: published,
        role: role,
        basePath: destinationPath,
        debugIoHook: debugIoHook,
      );
    } else if (noncePath != null) {
      // 只删本次确实创建成功的 nonce 文件；固定槽从不在这里被触碰。
      await _deleteQuietly(noncePath);
    }
  }
}

/// 把一个 sqlite 库合并进 [targetPath]（[sourceBytes] 版本）。
///
/// 便捷包装：先把字节落到 [targetPath] 同目录的临时文件（充当不可变输入），
/// 语义与 [mergeSqliteDatabase] 完全相同。
///
/// 临时输入在 `COMMIT` 之后才删除，因此"删除失败"不等于合并失败：
/// 此时抛 [SqliteInputCleanupException]（`committed == true`），调用方应按
/// 已提交处理并重试清理。下一次**不同字节**的导入也不会被卡住：固定槽的归属由
/// owner sidecar 证明，不靠"字节与这次相同"（见 [SqliteTempInputOwnership]）。
/// 只做收尾时调用 [discardOwnedSqliteTempInput]。
Future<bool> mergeSqliteDatabases({
  required String targetPath,
  required Uint8List sourceBytes,
  int batchSize = kSqliteMergeDefaultBatchSize,
  void Function(int rowsCopied, String table)? onProgress,
  Future<void> Function(String path, String point)? debugIoHook,
}) {
  // 认领 → 写入 → 合并 → 收尾是连续窗口，必须与其它固定槽使用者互斥。
  return _withOwnedSlotLock(
    () => _mergeSqliteDatabasesLocked(
      targetPath: targetPath,
      sourceBytes: sourceBytes,
      batchSize: batchSize,
      onProgress: onProgress,
      debugIoHook: debugIoHook,
    ),
  );
}

Future<bool> _mergeSqliteDatabasesLocked({
  required String targetPath,
  required Uint8List sourceBytes,
  required int batchSize,
  required void Function(int rowsCopied, String table)? onProgress,
  required Future<void> Function(String path, String point)? debugIoHook,
}) async {
  const role = SqliteTempInputRole.mergeSource;
  final tempPath = sqliteTempInputPath(role, targetPath);
  await File(tempPath).parent.create(recursive: true);
  final ownsFixedSlot = await _claimOwnedSqliteInput(
    role: role,
    basePath: targetPath,
    debugIoHook: debugIoHook,
  );
  var committed = false;
  Object? originalError;
  // 走 nonce 旁路时记录**实际创建成功**的那个一次性文件；`null` 表示本次没有
  // nonce 文件需要清理。绝不能先塞 `tempPath` 占位：`_writeNonceSqliteInput` 抛错
  // 时赋值不会发生，若占位值是固定槽路径，finally 就会把刚判定为 unreadable、
  // 本该原样保留的残留删掉——既失败又丢证据。
  String? noncePath;
  try {
    // 固定槽被 unreadable 残留占着时改走一次性 nonce 文件：业务必须能做完，
    // 而那份残留既不能删也不能覆盖。
    final String sourcePath;
    if (ownsFixedSlot) {
      await _writeSqliteInput(
          role, targetPath, tempPath, sourceBytes, debugIoHook);
      sourcePath = tempPath;
    } else {
      sourcePath = noncePath = await _writeNonceSqliteInput(
          role, targetPath, sourceBytes, debugIoHook);
    }
    final merged = await mergeSqliteDatabase(
      targetPath: targetPath,
      sourcePath: sourcePath,
      batchSize: batchSize,
      onProgress: onProgress,
    );
    committed = true;
    return merged;
  } catch (error) {
    originalError = error;
    rethrow;
  } finally {
    if (ownsFixedSlot) {
      await _cleanupOwnedSqliteInput(
        tempPath,
        originalError: originalError,
        committed: committed,
        role: role,
        basePath: targetPath,
        debugIoHook: debugIoHook,
      );
    } else if (noncePath != null) {
      // 只删本次确实创建成功的 nonce 文件；固定槽从不在这里被触碰。
      await _deleteQuietly(noncePath);
    }
  }
}

/// 只清理本层为 [basePath] 留下的临时输入，不重放合并/写入。
///
/// 供"业务已提交、只剩清理"这条路径使用（提交后清理失败、下一轮预检、
/// 或 F2 读完自己的终态收据后收尾）。**不会**重新合并、也不会改写目标库。
///
/// 归属只由 owner sidecar 判定（见 [SqliteTempInputOwnership]）：sidecar 合法、
/// `role`/`slot` 一致、且固定槽主文件摘要等于 sidecar 记录的摘要时才删除；
/// 否则**拒绝**并保留一切（外来同名、证据损坏、0 字节槽都算不可证明）。
/// 清理失败时 sidecar 会保留，因此可以反复调用直到成功。
Future<SqliteTempInputRecovery> discardOwnedSqliteTempInput({
  required SqliteTempInputRole role,
  required String basePath,
  Future<void> Function(String path, String point)? debugIoHook,
}) {
  return _withOwnedSlotLock(
    () => _recoverOwnedSlot(
      role: role,
      basePath: basePath,
      debugIoHook: debugIoHook,
      throwOnBlocked: true,
    ),
  );
}

/// 生产预检回收：清掉两个固定槽里**可验证为自有**的残留，绝不动无法证明归属的文件。
///
/// 这是 T 导入入口在动任何库之前调用的唯一入口（见 `UserDataTransfer.import`）。
/// 它不重放合并/写入，也不读目标库；无法证明归属的槽只作为 `blockedSlots`
/// 上报给调用方决定，同样**不会删除**。
///
/// **不抛异常**：回收是"尽力而为的前置清理"，任何探测/删除故障（被占用、权限、
/// AV 扫描）都折算成 `blockedSlots`，绝不因为清不掉旧残留就让一个有效导入包失败
/// ——那会让残留与"每次导入都失败"互相锁死。整个回收过程持固定槽互斥锁，避免与
/// 另一个导入的写入窗口交错。
Future<SqliteTempInputRecovery> recoverOwnedSqliteTempInputs({
  required String dataPath,
  required Iterable<String> databaseFileNames,
  Future<void> Function(String path, String point)? debugIoHook,
}) async {
  return _withOwnedSlotLock(() async {
    var accumulated = SqliteTempInputRecovery.empty;
    for (final fileName in databaseFileNames) {
      final basePath = p.join(dataPath, fileName);
      for (final role in SqliteTempInputRole.values) {
        final partial = await _recoverOwnedSlot(
          role: role,
          basePath: basePath,
          debugIoHook: debugIoHook,
          throwOnBlocked: false,
        );
        accumulated = accumulated.merge(partial);
      }
    }
    return accumulated;
  });
}

/// 一次预检回收的结果（只描述**本层**固定槽，不含业务结论）。
class SqliteTempInputRecovery {
  const SqliteTempInputRecovery({
    this.cleanedSlots = const <String>[],
    this.blockedSlots = const <String>[],
    this.unreadableSlots = const <String>[],
  });

  static const SqliteTempInputRecovery empty = SqliteTempInputRecovery();

  /// 已证明归属并清理成功的固定槽。
  final List<String> cleanedSlots;

  /// 证据明确不可信、因此**原样保留**的固定槽（外来同名/owner 非法/不符）。
  final List<String> blockedSlots;

  /// 探测读不出来、真伪未知的固定槽。**不影响业务**：调用方会绕行固定槽，
  /// 这些文件原样保留，等环境恢复后由下一次预检收敛。
  final List<String> unreadableSlots;

  bool get hasBlocked => blockedSlots.isNotEmpty;

  SqliteTempInputRecovery merge(SqliteTempInputRecovery other) =>
      SqliteTempInputRecovery(
        cleanedSlots: <String>[...cleanedSlots, ...other.cleanedSlots],
        blockedSlots: <String>[...blockedSlots, ...other.blockedSlots],
        unreadableSlots: <String>[
          ...unreadableSlots,
          ...other.unreadableSlots,
        ],
      );
}

/// 固定槽回收：先判定归属，再删除。
///
/// 归属判定只认 owner sidecar：**不**看"字节是否与本次 payload 相同"（下一个包
/// 必然不同），也**不**把 0 字节当自有。证据不合法或槽外文件一律保留。
Future<SqliteTempInputRecovery> _recoverOwnedSlot({
  required SqliteTempInputRole role,
  required String basePath,
  required Future<void> Function(String path, String point)? debugIoHook,
  required bool throwOnBlocked,
}) async {
  final slot = sqliteTempInputPath(role, basePath);
  final verdict = await _inspectOwnedSlot(
    role: role,
    basePath: basePath,
  );
  if (verdict == _SlotVerdict.blocked) {
    if (throwOnBlocked) {
      throw UserDataSqliteException('临时 SQLite 输入无法证明归属，拒绝清理：$slot');
    }
    return SqliteTempInputRecovery(blockedSlots: <String>[slot]);
  }
  if (verdict == _SlotVerdict.unreadable) {
    // 读不出来就别动它：不删、不认领。只报告"暂不可读"，业务由 nonce 旁路继续。
    if (throwOnBlocked) {
      throw UserDataSqliteException('临时 SQLite 输入暂不可读，拒绝清理：$slot');
    }
    return SqliteTempInputRecovery(unreadableSlots: <String>[slot]);
  }
  if (verdict == _SlotVerdict.empty) return SqliteTempInputRecovery.empty;
  var failures = await _deleteSlotFamily(slot, debugIoHook);
  if (failures.isEmpty) {
    // 槽家族已清净才轮到 owner；否则 owner 是唯一还能证明归属的证据。
    failures = await _deleteOwnerFamily(slot, debugIoHook);
  }
  if (failures.isEmpty) {
    return SqliteTempInputRecovery(cleanedSlots: <String>[slot]);
  }
  if (throwOnBlocked) {
    throw SqliteInputCleanupException(
      'SQLite 临时输入清理失败：${failures.join('；')}',
      path: slot,
      committed: true,
      role: role,
      basePath: basePath,
    );
  }
  return SqliteTempInputRecovery(blockedSlots: <String>[slot]);
}

enum _SlotVerdict {
  /// 固定槽与 owner 都不存在：无事可做。
  empty,

  /// owner 合法且与槽内容一致：可证明自有，允许删除。
  owned,

  /// 存在东西且证据**明确不属于本层**（外来同名、owner 内容非法/不符、非普通文件）：
  /// 保守失败，**不删**，也绝不覆盖。
  blocked,

  /// 探测本身读不出来（owner 被占用、权限不足、路径瞬断、非 UTF-8 字节）：
  /// **证据真伪未知**。既不能当自有删，也不该让有效包失败——调用方改用一次性
  /// nonce scratch 绕过固定槽，原文件原样保留。
  unreadable,
}

/// 判定固定槽归属；只读，不删任何文件。
///
/// 只有三种情况算**自有**：
/// 1. owner 合法、role/slot/target 匹配，且槽主文件摘要等于 owner 记录的摘要；
/// 2. owner 合法但槽不存在（上次 owner 已发布、payload 未发布）；
/// 3. 槽与 owner 都不存在，只剩本层独占命名的 `.wip` scratch。
///
/// 其余分两类，**处置不同**：
/// - `blocked`：证据明确不可信（外来同名、owner JSON 非法/字段不符、非普通文件）。
///   这是"别人的文件"或"恶意/损坏证据"，保守失败。
/// - `unreadable`：只读探测抛异常，真伪未知。**不得**因此判业务失败（否则残留 +
///   每次导入失败互相锁死），也不得删——只让调用方绕开固定槽。
///
/// 为什么 owner 非法算 `blocked` 而不是 `unreadable`：本层的写入顺序保证"已发布的
/// owner 一定是完整写好的"（先写 `.wip` 再 rename），所以已发布却解析不出来的 owner
/// 只可能来自外部或磁盘损坏，不是本层的崩溃残留。
Future<_SlotVerdict> _inspectOwnedSlot({
  required SqliteTempInputRole role,
  required String basePath,
}) async {
  try {
    return await _inspectOwnedSlotUnsafe(role: role, basePath: basePath);
  } catch (_) {
    // 只读探测出的 IO/解码异常：真伪未知，保留原文件、交给调用方绕行。
    return _SlotVerdict.unreadable;
  }
}

Future<_SlotVerdict> _inspectOwnedSlotUnsafe({
  required SqliteTempInputRole role,
  required String basePath,
}) async {
  final slot = sqliteTempInputPath(role, basePath);
  final ownerPath = sqliteTempInputOwnerPath(role, basePath);
  final slotType = await FileSystemEntity.type(slot, followLinks: false);
  final ownerType = await FileSystemEntity.type(ownerPath, followLinks: false);
  final hasScratch = await FileSystemEntity.type(
          '$slot$kSqliteTempInputScratchSuffix',
          followLinks: false) !=
      FileSystemEntityType.notFound;
  final hasOwnerScratch = await FileSystemEntity.type(
          '$ownerPath$kSqliteTempInputScratchSuffix',
          followLinks: false) !=
      FileSystemEntityType.notFound;
  final hasSidecars = await _hasSqliteSidecar(slot);

  if (slotType == FileSystemEntityType.notFound &&
      ownerType == FileSystemEntityType.notFound) {
    // 没有 payload、没有证据，只剩本层独占命名的 scratch：可证明是写入中断。
    if (hasScratch || hasOwnerScratch) return _SlotVerdict.owned;
    if (hasSidecars) return _SlotVerdict.blocked;
    return _SlotVerdict.empty;
  }
  if (slotType != FileSystemEntityType.notFound &&
      slotType != FileSystemEntityType.file) {
    return _SlotVerdict.blocked;
  }
  if (ownerType != FileSystemEntityType.notFound &&
      ownerType != FileSystemEntityType.file) {
    return _SlotVerdict.blocked;
  }
  final ownership = ownerType == FileSystemEntityType.file
      ? SqliteTempInputOwnership.tryDecode(await File(ownerPath).readAsString())
      : null;
  if (ownership == null ||
      ownership.role != role ||
      !_samePath(ownership.slotPath, slot) ||
      !_samePath(ownership.targetPath, basePath)) {
    return _SlotVerdict.blocked;
  }
  if (slotType == FileSystemEntityType.file) {
    if (!await _fileSha256Matches(slot, ownership.payloadSha256)) {
      return _SlotVerdict.blocked;
    }
  }
  // 槽不存在但 owner 合法：上次"owner 已写、payload 未 rename"或收尾中断。
  return _SlotVerdict.owned;
}

Future<bool> _hasSqliteSidecar(String slot) async {
  for (final suffix in const <String>['-journal', '-wal', '-shm']) {
    if (await FileSystemEntity.type('$slot$suffix', followLinks: false) !=
        FileSystemEntityType.notFound) {
      return true;
    }
  }
  return false;
}

Future<void> _deleteIfPresent(
  String candidate,
  Future<void> Function(String path, String point)? debugIoHook,
) async {
  final type = await FileSystemEntity.type(candidate, followLinks: false);
  if (type == FileSystemEntityType.notFound) return;
  if (type != FileSystemEntityType.file) {
    throw FileSystemException('SQLite 临时输入清理对象不是普通文件', candidate);
  }
  await debugIoHook?.call(candidate, 'beforeDelete');
  await _deleteRequiredSqliteInput(candidate);
}

bool _samePath(String left, String right) =>
    p.normalize(p.absolute(left)) == p.normalize(p.absolute(right));

/// 逐块比对文件摘要与给定 sha256（小写十六进制）。
///
/// 不把整库读进堆；空文件也会得到一个确定的摘要，因此"0 字节"**不会**被当成
/// 自有——除非 owner sidecar 明确记的正是那份 0 字节内容。
Future<bool> _fileSha256Matches(String path, String expectedSha256) async {
  final file = File(path);
  RandomAccessFile? handle;
  try {
    handle = await file.open();
    final output = _DigestSink();
    final input = sha256.startChunkedConversion(output);
    const chunk = 64 * 1024;
    while (true) {
      final bytes = await handle.read(chunk);
      if (bytes.isEmpty) break;
      input.add(bytes);
    }
    input.close();
    return output.value.toString() == expectedSha256;
  } finally {
    try {
      await handle?.close();
    } catch (_) {}
  }
}

/// `sha256.startChunkedConversion` 的最小收集器（不把整库读进堆）。
class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

/// 固定槽的认领：先按 owner sidecar 判定归属，再决定回收还是拒绝。
///
/// 与 payload 无关——上一次是另一个包也能认出来（sidecar 记的是"上次那份字节"的
/// 摘要，不是"这次这份"）。只有三类情况允许动手：
/// 1. 槽与 owner 都不存在，只剩本层独占命名的 `.wip`；
/// 2. owner 合法、role/slot 匹配、槽主文件摘要 == owner 摘要；
/// 3. 槽不存在但 owner 合法（上次 owner 已写、payload 未发布）。
///
/// 返回值表示**能否继续使用固定槽**：
/// - `true`：槽已空或已回收干净，调用方按原计划写固定槽；
/// - `false`：固定槽被 `unreadable` 残留占着（证据真伪未知），调用方必须改用
///   一次性 nonce scratch 绕开它。原文件**原样保留**，不会被删也不会被覆盖。
///
/// `blocked`（外来同名、owner 非法/不符、非普通文件）仍然直接抛错——那是别人的
/// 东西或明确的坏证据，静默绕行等于替用户隐藏冲突。
///
/// 注意这里**不接收本次 payload**：归属只看 sidecar，因此上一个包与本包字节不同
/// 也能正确回收；用"字节与这次相同"当前置条件正是必须修掉的缺陷。
Future<bool> _claimOwnedSqliteInput({
  required SqliteTempInputRole role,
  required String basePath,
  required Future<void> Function(String path, String point)? debugIoHook,
}) async {
  final slot = sqliteTempInputPath(role, basePath);
  final verdict = await _inspectOwnedSlot(
    role: role,
    basePath: basePath,
  );
  switch (verdict) {
    case _SlotVerdict.empty:
      return true;
    case _SlotVerdict.unreadable:
      // 读不出来不等于可以删，也不等于业务必须失败：让调用方绕开固定槽。
      return false;
    case _SlotVerdict.blocked:
      throw UserDataSqliteException('临时 SQLite 输入已存在且无法证明归属，拒绝覆盖：$slot');
    case _SlotVerdict.owned:
      var failures = await _deleteSlotFamily(slot, debugIoHook);
      if (failures.isEmpty) {
        failures = await _deleteOwnerFamily(slot, debugIoHook);
      }
      if (failures.isNotEmpty) {
        // 槽家族或旧 owner 没清干净就写新 payload：会与旧证据混在一起，
        // 且 Windows 上 `rename` 不能覆盖既有目标文件。明确失败而不是静默继续。
        throw SqliteInputCleanupException(
          'SQLite 临时输入回收失败：${failures.join('；')}',
          path: slot,
          committed: false,
          role: role,
          basePath: basePath,
        );
      }
      return true;
  }
}

/// 固定槽不可用（`unreadable`）时的一次性旁路临时文件路径。
///
/// basename 由目标库名 + 固定槽名 + 单调递增计数 + 纳秒时间戳组成，**全部来自
/// 本进程**，不接受任何外部字符串拼接，所以外部无法通过 owner evidence 影响它。
/// 目录固定为 `<dataPath>`（[UserDataTransfer.dataPath] 决定的固定根），不跨目录。
String _nonceScratchPath(SqliteTempInputRole role, String basePath) {
  final counter = _nonceCounter++;
  final stamp = DateTime.now().microsecondsSinceEpoch;
  return p.join(
    p.dirname(basePath),
    '.picakeep_nonce_${p.basename(basePath)}'
    '_${role.name}_${counter}_$stamp',
  );
}

int _nonceCounter = 0;

/// 写一份**仅本进程本次使用**的输入副本，并返回其路径。
///
/// 与 [_writeSqliteInput] 的差别：不写 owner sidecar、不占固定槽，因此不存在
/// "证据"语义——它只服务眼前这一次 merge/校验，用完由调用方自行删除。这样固定槽
/// 里的 `unreadable` 残留既不会被删、也不会被覆盖，业务又能照常进行。
///
/// `basePath` 已由调用方限定在 [UserDataTransfer.dataPath] 决定的固定根下（见
/// [_nonceScratchPath]），外部无法通过 owner evidence 影响这里的路径拼接。
Future<String> _writeNonceSqliteInput(
  SqliteTempInputRole role,
  String basePath,
  Uint8List bytes,
  Future<void> Function(String path, String point)? debugIoHook,
) async {
  final path = _nonceScratchPath(role, basePath);
  await _writeScratch(path, bytes, debugIoHook);
  return path;
}

/// 落盘：写 payload 的 `.wip` → 写 owner 的 `.wip` → 发布 owner → 发布 payload。
///
/// **owner 先于 payload 可见**，所以"固定槽存在"永远伴随可验证证据；任一步中断
/// 只会留下 `.wip`（本层独占命名，可回收）或"有 owner 无 payload"（下次按可回收
/// 处理）。两次 rename 都不跨目录。
Future<void> _writeSqliteInput(
  SqliteTempInputRole role,
  String basePath,
  String slot,
  Uint8List bytes,
  Future<void> Function(String path, String point)? debugIoHook,
) async {
  final scratch = '$slot$kSqliteTempInputScratchSuffix';
  final ownerPath = '$slot$kSqliteTempInputOwnerSuffix';
  final ownerScratch = '$ownerPath$kSqliteTempInputScratchSuffix';
  // payload → scratch
  await _writeScratch(scratch, bytes, debugIoHook);
  // owner → scratch → 发布。owner 里记的是**本次 payload** 的摘要与本次目标库。
  final ownership = SqliteTempInputOwnership(
    role: role,
    slotPath: p.normalize(p.absolute(slot)),
    targetPath: p.normalize(p.absolute(basePath)),
    payloadSha256: sha256.convert(bytes).toString(),
  );
  await _writeScratch(
    ownerScratch,
    utf8.encode(jsonEncode(ownership.toJson())),
    debugIoHook,
  );
  await File(ownerScratch).rename(ownerPath);
  await File(scratch).rename(slot);
}

Future<void> _writeScratch(
  String scratch,
  List<int> bytes,
  Future<void> Function(String path, String point)? debugIoHook,
) async {
  RandomAccessFile? handle;
  Object? failure;
  StackTrace? failureStack;
  try {
    handle = await File(scratch).open(mode: FileMode.writeOnly);
    // 故障点报的是**实际正在写**的文件（scratch），不是发布后的固定槽。
    await debugIoHook?.call(scratch, 'afterOpen');
    await handle.writeFrom(bytes);
    await debugIoHook?.call(scratch, 'beforeFlush');
    await handle.flush();
  } catch (error, stack) {
    failure = error;
    failureStack = stack;
  }
  try {
    await handle?.close();
  } catch (closeError) {
    throw UserDataSqliteException(
        'SQLite 输入句柄关闭失败：$scratch；'
        '原写入错误：$failure',
        cause: closeError);
  }
  if (failure != null) {
    try {
      await _deleteRequiredSqliteInput(scratch);
    } catch (_) {
      // scratch 的残留下次落盘时会被 [_claimOwnedSqliteInput] 回收；
      // 这里保留原写入错误，不把它改写成"清理失败"。
    }
    Error.throwWithStackTrace(failure, failureStack!);
  }
}

Future<void> _deleteRequiredSqliteInput(String candidate) async {
  await File(candidate).delete();
  if (await FileSystemEntity.type(candidate, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw FileSystemException('SQLite 临时输入清理后文件仍存在', candidate);
  }
}

/// 删除固定槽本体、伴生文件与 payload scratch；返回逐项失败描述。
Future<List<String>> _deleteSlotFamily(
  String slot,
  Future<void> Function(String path, String point)? debugIoHook,
) async {
  final failures = <String>[];
  for (final candidate in <String>[
    '$slot$kSqliteTempInputScratchSuffix',
    '$slot-journal',
    '$slot-wal',
    '$slot-shm',
    slot,
  ]) {
    try {
      await _deleteIfPresent(candidate, debugIoHook);
    } catch (cleanupError) {
      failures.add('$candidate：$cleanupError');
    }
  }
  return failures;
}

/// 删除 owner sidecar 与其 scratch；返回逐项失败描述。
Future<List<String>> _deleteOwnerFamily(
  String slot,
  Future<void> Function(String path, String point)? debugIoHook,
) async {
  final ownerPath = '$slot$kSqliteTempInputOwnerSuffix';
  final failures = <String>[];
  for (final candidate in <String>[
    '$ownerPath$kSqliteTempInputScratchSuffix',
    ownerPath,
  ]) {
    try {
      await _deleteIfPresent(candidate, debugIoHook);
    } catch (cleanupError) {
      failures.add('$candidate：$cleanupError');
    }
  }
  return failures;
}

/// 清理固定槽、伴生文件与 owner sidecar；[committed] 决定失败时抛出的异常语义。
///
/// **owner sidecar 只在槽家族全部删净后才删**。因此任何一次删除失败都还留着可
/// 验证证据，[discardOwnedSqliteTempInput] 可以重试到成功；绝不会出现"报了
/// committed 却把唯一凭据删掉、残留再也无法证明归属"。
///
/// [debugIoHook] 的 `beforeDelete` 点在**每个**候选文件删除前触发，让"删除失败"
/// 能被真实注入（而不是靠权限或只读盘）；它不会改变删除顺序或所有权判定。
Future<void> _cleanupOwnedSqliteInput(
  String path, {
  required Object? originalError,
  required bool committed,
  SqliteTempInputRole? role,
  String? basePath,
  Future<void> Function(String path, String point)? debugIoHook,
}) async {
  final failures = await _deleteSlotFamily(path, debugIoHook);
  if (failures.isEmpty) {
    // 槽已确定清空：这时删 owner 才是安全的（它已不描述任何残留）。
    failures.addAll(await _deleteOwnerFamily(path, debugIoHook));
  }
  if (failures.isEmpty) return;
  throw SqliteInputCleanupException(
      'SQLite 临时输入清理失败：${failures.join('；')}；'
      '原操作错误：$originalError',
      cause: originalError,
      path: path,
      committed: committed,
      role: role,
      basePath: basePath);
}

/// 把 [sourcePath] 这份 sqlite 库**在单个事务里**合并进 [targetPath]。
///
/// ## 为什么是合并而不是替换
///
/// 直接覆盖会把用户在本应用里已经积累的历史 / 收藏抹掉。而这些表的**主键都已
/// 实测确认**（`history.target`、`image_favorites(id,ep,page)`、
/// 各收藏夹表 `(target,type)`、`folder_order/folder_sync.folder_name`），
/// 所以 `INSERT OR REPLACE` 能干净地做到"以导入包为准、其余保留"。
///
/// ## 三个必须处理的细节
///
/// 1. **收藏夹表是动态创建的**：`local_favorite.db` 里每个自定义收藏夹就是一张
///    表，目标库大概率没有。所以要先按源库的 `CREATE TABLE` 建表再插数据 ——
///    只做 `INSERT` 会静默丢掉所有收藏夹。
/// 2. **列取交集**：两边 schema 若有差异（本应用是衍生版，将来可能加列），
///    只搬共同列，避免整表 SQL 报错导致整个导入失败。
/// 3. **单事务**：整包要么全进要么全不进。中途任一步失败（磁盘满、目标库被占用、
///    表结构冲突）都回滚，不会留下"一半的表已导入"的可见中间态。旧实现逐表
///    autocommit 正是 §5.4.6 要求替换的行为。
///
/// [sourcePath] 是**不可变输入副本**（durable import 在动目标库前保存的那份），
/// 通过 `ATTACH` 只读取它：大库不必整份进 Dart 堆，重复合并也不会改变输入。
///
/// 目标文件不存在时由 SQLite 直接创建，**不做字节级覆盖**：覆盖会绕开 SQLite 的
/// WAL 恢复，把旧库遗留的 `-wal` 应用到新文件上。
///
/// ## 幂等性
///
/// `INSERT OR REPLACE` 以主键为准，同一份输入**重复合并结果相同**，因此"每个
/// commit 窗口失败后重启重放"不会产生副本。这是 §5.4.6 "任何 commit 窗口可重试
/// 且幂等"在数据库侧的依据；不是靠"记得自己做过"来判断的。
///
/// ## 不阻塞界面
///
/// 每搬完 [batchSize] 行就让出一次事件循环（事务边界不变，快照语义不变）。
/// 有 rowid 的表按 rowid 分批；`WITHOUT ROWID` 表整表单语句搬运后让出一次。
///
/// 返回 true 表示执行了合并；false 表示包里没有可搬的表。
Future<bool> mergeSqliteDatabase({
  required String targetPath,
  required String sourcePath,
  int batchSize = kSqliteMergeDefaultBatchSize,
  void Function(int rowsCopied, String table)? onProgress,
}) async {
  final source = File(sourcePath);
  if (!await source.exists()) {
    throw UserDataSqliteException('导入输入库不存在：$sourcePath');
  }
  if (await source.length() == 0) {
    return false;
  }
  if (!await isSqliteDatabaseFile(sourcePath)) {
    throw SqliteNotADatabaseException(sourcePath);
  }

  final chunk = batchSize < 1 ? kSqliteMergeDefaultBatchSize : batchSize;
  Database? db;
  try {
    db = sqlite3.open(targetPath);
    db.execute('PRAGMA busy_timeout = 5000');
    db.execute('PRAGMA foreign_keys = OFF');
    db.execute('ATTACH DATABASE ? AS src', [sourcePath]);

    final sourceTables = db.select(
      "select name, sql from src.sqlite_master "
      "where type='table' order by rowid",
    );
    if (sourceTables.isEmpty) {
      db.execute('DETACH DATABASE src');
      return false;
    }

    db.execute('BEGIN IMMEDIATE');
    var copied = 0;
    try {
      final createdTables = <String>{};
      for (final row in sourceTables) {
        final table = row['name'] as String? ?? '';
        if (table.isEmpty ||
            asciiLowerFavoriteGroupName(table).startsWith('sqlite_')) {
          continue;
        }
        final createSql = (row['sql'] as String? ?? '').trim();

        final sourceColumns = _columnsOf(db, 'src', table);
        if (sourceColumns.isEmpty) continue;

        final targetColumns = _columnsOf(db, 'main', table);
        final List<String> columns;
        if (targetColumns.isEmpty) {
          // 目标没有这张表：用源库的建表语句补上（收藏夹表走这条路径）。
          if (createSql.isEmpty) continue;
          db.execute(createSql);
          createdTables.add(table);
          columns = sourceColumns;
        } else {
          final targetColumnKeys =
              targetColumns.map(asciiLowerFavoriteGroupName).toSet();
          columns = sourceColumns
              .where((name) =>
                  targetColumnKeys.contains(asciiLowerFavoriteGroupName(name)))
              .toList(growable: false);
          if (columns.isEmpty) continue;
        }

        final hasRowid = !createSql.toUpperCase().contains('WITHOUT ROWID');
        if (!hasRowid) {
          _insertBatch(db, table: table, columns: columns);
          copied += db.getUpdatedRows();
          onProgress?.call(copied, table);
          await Future<void>.delayed(Duration.zero);
          continue;
        }

        int? lastRowid;
        while (true) {
          final lowerBound = lastRowid == null ? '' : 'where rowid > ? ';
          final boundaryArgs = <Object?>[
            if (lastRowid != null) lastRowid,
            chunk,
          ];
          final boundary = db.select(
            'select max(rowid) as m from ('
            'select rowid from src."${_quote(table)}" '
            '$lowerBound order by rowid limit ?)',
            boundaryArgs,
          );
          final next = boundary.isEmpty ? null : boundary.first['m'] as int?;
          if (next == null) break;
          final where =
              lastRowid == null ? 'rowid <= ?' : 'rowid > ? and rowid <= ?';
          final whereArgs =
              lastRowid == null ? <Object?>[next] : <Object?>[lastRowid, next];
          _insertBatch(
            db,
            table: table,
            columns: columns,
            where: where,
            whereArgs: whereArgs,
          );
          copied += db.getUpdatedRows();
          lastRowid = next;
          onProgress?.call(copied, table);
          await Future<void>.delayed(Duration.zero);
        }
      }
      // 新建的表补上源库的索引；已存在的表不动其索引（历史数据可能有重复行，
      // 套上唯一索引会让整个导入失败）。
      if (createdTables.isNotEmpty) {
        _createSourceIndexes(db, createdTables);
      }
      db.execute('COMMIT');
      return true;
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
      rethrow;
    } finally {
      try {
        db.execute('DETACH DATABASE src');
      } catch (_) {}
    }
  } on SqliteException catch (error) {
    throw UserDataSqliteException('合并数据库失败：$targetPath', cause: error);
  } finally {
    db?.dispose();
  }
}

/// 为本次新建的目标表补建源库的同名索引。
void _createSourceIndexes(Database db, Set<String> tables) {
  final rows = db.select(
    "select name, tbl_name, sql from src.sqlite_master "
    "where type='index' and sql is not null",
  );
  for (final row in rows) {
    final table = row['tbl_name'] as String? ?? '';
    if (!tables.contains(table)) continue;
    try {
      db.execute(row['sql'] as String);
    } catch (_) {
      // 索引只是查询加速与唯一性约束；补建失败不应让整包导入失败。
    }
  }
}

/// 列出某个库（`main` / `src`）里某张表的列名。
List<String> _columnsOf(Database db, String schema, String table) {
  try {
    return db
        .select('pragma $schema.table_info("${_quote(table)}")')
        .map((c) => c['name'] as String? ?? '')
        .where((name) => name.isNotEmpty)
        .toList(growable: false);
  } catch (_) {
    return const <String>[];
  }
}

/// 把 [columns] 这些列从 `src` 搬到 `main`；主键冲突时以 src 为准。
void _insertBatch(
  Database db, {
  required String table,
  required List<String> columns,
  String? where,
  List<Object?> whereArgs = const <Object?>[],
}) {
  final escapedTable = _quote(table);
  final columnList = columns.map((c) => '"${_quote(c)}"').join(', ');
  final clause = where == null ? '' : ' WHERE $where';
  db.execute(
    'INSERT OR REPLACE INTO main."$escapedTable" ($columnList) '
    'SELECT $columnList FROM src."$escapedTable"$clause',
    whereArgs,
  );
}

String _quote(String identifier) => identifier.replaceAll('"', '""');

/// SQLite 字符串字面量：单引号内的单引号写成两个。
String _sqlLiteral(String value) => "'${value.replaceAll("'", "''")}'";

String _decodeHeader(List<int> bytes) {
  if (bytes.length < _kSqliteHeader.length) return '';
  final codes = <int>[];
  for (final byte in bytes.take(_kSqliteHeader.length)) {
    if (byte == 0) break;
    codes.add(byte);
  }
  return String.fromCharCodes(codes);
}

bool _isBusy(SqliteException error) {
  const busy = 5;
  const locked = 6;
  final code = error.resultCode;
  return code == busy || code == locked;
}

bool _isNotADatabase(SqliteException error) => error.resultCode == 26;

/// 量一下产物的大小；[verify] 为真时额外做一次 `quick_check`。
///
/// 快照写出后做完整性校验，避免把"看起来写成功"的坏文件打进备份包。
Future<int> _measure(String path, {required bool verify}) async {
  final file = File(path);
  if (!await file.exists()) {
    throw UserDataSqliteException('SQLite 快照未生成：$path');
  }
  final length = await file.length();
  if (length == 0) {
    throw UserDataSqliteException('SQLite 快照为空文件：$path');
  }
  if (!verify) return length;
  Database? check;
  try {
    check = sqlite3.open(path, mode: OpenMode.readOnly);
    final result = check.select('PRAGMA quick_check');
    final value = result.isEmpty
        ? ''
        : (result.first.values.first?.toString() ?? '').toLowerCase();
    if (value != 'ok') {
      throw UserDataSqliteException('SQLite 快照校验未通过：$value');
    }
  } on SqliteException catch (error) {
    throw UserDataSqliteException('SQLite 快照校验失败', cause: error);
  } finally {
    check?.dispose();
  }
  return length;
}

/// 清掉目标位置及其 SQLite 伴生文件，保证快照是"全新一份"。
Future<void> _prepareDestination(String path) async {
  await File(path).parent.create(recursive: true);
  await _deleteQuietly(path);
  for (final suffix in const <String>['-journal', '-wal', '-shm']) {
    await _deleteQuietly('$path$suffix');
  }
}

Future<void> _deleteQuietly(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) {
      await file.delete();
    }
  } catch (_) {}
}
