/// 跨平台磁力（BitTorrent）下载引擎的**纯 Dart 抽象**。
///
/// 本文件只依赖 `dart:`，不 import Flutter、不 import 任何平台实现——
/// 这样 81（Android libtorrent4j）/ 82（Windows aria2）可以各自实现，83 只依赖
/// 这套接口分派，而接口语义可以用 `dart test` 直接锁住。
///
/// ## 语义总览（80 与 81/82 的共同契约，79 §4.4）
///
/// ```text
/// idle ──start──> downloading ──完成──> completed（终态）
///                    │  ▲
///                 pause │ resume
///                    ▼  │
///                  paused
/// downloading/paused ──cancel──> cancelled（终态）
/// downloading/paused ──失败────> error（终态）
/// ```
///
/// - **终态之后 `receivedBytes` 不再变化**；实现可以让快照流在终态后关闭，
///   也可以保留最后一个快照，但不得继续上报增长。
/// - **`receivedBytes` 单调不减**（同一任务内）；`totalBytes` 在拿到元数据后固定。
/// - 速度是**瞬时**值（字节/秒），没有数据流动时为 0，不是平均值。
///
/// ## 为什么是 `Stream<MagnetEngineSnapshot>` 而不是回调 / EventChannel
///
/// 81 的 MethodChannel + EventChannel 与 82 的 aria2 JSON-RPC 轮询都能自然映射成
/// "一串不可变快照"：实现方只管往 `StreamController` 里 `add`，消费方（83）
/// 只管 `listen` 并把差量交给既有测速计时器。取消 = 取消订阅或置旗标，
/// 不要求实现方理解业务层的暂停/取消语义。
library;

import 'dart:typed_data';

/// 磁力任务的六种状态。81/82 必须完整实现这六个，不得新增"隐藏态"。
enum MagnetEngineState {
  /// 已创建但尚未开始（`start` 之前的逻辑态；实现可不对外产出该态的快照）。
  idle,

  /// 正在下载（含"已添加种子、正在解析元数据"）。
  downloading,

  /// 已暂停：会话与已下载文件都保留，恢复后从断点继续。
  paused,

  /// 已完成：`receivedBytes` 达到 `totalBytes`（或引擎判定完成），之后不再增长。
  completed,

  /// 出错（无 peer 不算错；只有引擎/文件系统级失败才进此态）。
  error,

  /// 已取消：资源已释放，磁盘文件**未被删除**（清理归 83）。
  cancelled,
}

/// 某一时刻的任务快照。所有字段不可变，实现方每拍构造一个新对象即可。
class MagnetEngineSnapshot {
  const MagnetEngineSnapshot({
    required this.taskId,
    required this.state,
    required this.totalBytes,
    required this.receivedBytes,
    required this.uploadedBytes,
    required this.downloadSpeed,
    required this.uploadSpeed,
    required this.connectedPeers,
    this.errorMessage,
  });

  /// 与 [MagnetTaskSpec.taskId] 一致的业务任务 id（画廊级，不是引擎内部 hash）。
  final String taskId;

  final MagnetEngineState state;

  /// 内容总字节数；元数据未就绪时为 0。
  final int totalBytes;

  /// 已接收字节数，同一任务内单调不减；终态后不再变化。
  final int receivedBytes;

  /// 已上传字节数（做种/分享比统计用；`stopSeedingAfterComplete=true` 时完成后不应再增长）。
  final int uploadedBytes;

  /// 瞬时下载速度（字节/秒），无数据流动为 0。
  final int downloadSpeed;

  /// 瞬时上传速度（字节/秒），无上传为 0。
  final int uploadSpeed;

  /// 当前连接的 peer 数；实现拿不到时给 0。
  final int connectedPeers;

  /// [MagnetEngineState.error] 时的中文错误原因；其他状态为 null。
  final String? errorMessage;

  @override
  String toString() => 'MagnetEngineSnapshot($taskId, ${state.name}, '
      '$receivedBytes/$totalBytes, $downloadSpeed B/s, peers=$connectedPeers)';
}

/// 启动一个磁力任务所需的全部输入。
///
/// **`torrentBytes` 优先于 `magnetUri`**：两者都给时实现必须用 `torrentBytes`
/// （自带完整 tracker 列表，不依赖 DHT/外部 tracker，成功率更高）；只有
/// `torrentBytes` 为 null 时才解析 `magnetUri`。
class MagnetTaskSpec {
  const MagnetTaskSpec({
    required this.taskId,
    required this.downloadDirectory,
    required this.magnetUri,
    required this.expectedInfoHash,
    this.torrentBytes,
    this.stopSeedingAfterComplete = true,
  });

  /// 业务任务 id（画廊级）；同一 id 重复 start 见 [MagnetEngine.start] 的幂等约定。
  final String taskId;

  /// 下载目录（已由 83 创建为 `<下载根>/.magnet_temp/<taskId>/`）。
  final String downloadDirectory;

  /// 磁力链接；即使有 [torrentBytes] 也要求非空（便于日志/兜底）。
  final String magnetUri;

  /// 40 位十六进制 infohash（小写），**必须**与引擎原生解析出的 infohash 一致。
  final String expectedInfoHash;

  /// `.torrent` 原始字节；非 null 时优先使用。
  final Uint8List? torrentBytes;

  /// 完成后是否停止做种（默认 true）。
  ///
  /// - `true`：完成后**不产生上传流量**（Android `unsetFlags(auto_managed)` + `pause`；
  ///   Windows 在 `completedLength==totalLength` 后主动 `pause` 一次，**不删任务**）；
  /// - `false`：保持做种，上传速度/上传量正常上报。
  final bool stopSeedingAfterComplete;

  @override
  String toString() => 'MagnetTaskSpec($taskId, dir=$downloadDirectory, '
      'hash=$expectedInfoHash, torrentBytes=${torrentBytes?.length ?? 0})';
}

/// 磁力下载引擎。81/82 各实现一份；83 的工厂按平台分派。
///
/// 实现方必须遵守下列约定（均为 79 §4.4 的硬契约）：
abstract class MagnetEngine {
  /// 真探活：Android 检查原生库可加载且 CPU 为 arm64；Windows 检查 aria2c.exe
  /// 可定位且 JSON-RPC 握手成功。**失败返回 false，不抛异常**（能力查询不应让 UI 崩）。
  Future<bool> isAvailable();

  /// 开始（或接续）一个任务，成功返回该任务的快照流。
  ///
  /// **幂等**：同一 [MagnetTaskSpec.taskId]
  /// - 正在运行 ⇒ 返回**现有**流，不重复添加任务、不新建会话；
  /// - 已暂停 ⇒ 先内部恢复（等价 [resume]）再返回现有流；
  /// - 已终态（completed/cancelled/error）⇒ 在**同一目录重检**后重新添加
  ///   （文件级续传），并关闭旧流。
  ///
  /// **校验**：[MagnetTaskSpec.expectedInfoHash] 必须与引擎原生解析出的 infohash
  /// 一致，不一致时本方法的 Future 报错且**不产出任何快照**。
  ///
  /// 失败（引擎不可用、目录不可写、torrent 损坏等）用 Future 异常表达；
  /// 返回的流负责后续进度与终态（error 用快照表达）。
  Future<Stream<MagnetEngineSnapshot>> start(MagnetTaskSpec spec);

  /// 暂停**引擎已知且处于下载中**的任务：保留会话与文件，之后可用 [resume] 继续。
  ///
  /// **禁止用"重复 add 种子"代替 resume**（那会丢掉原有连接与进度）。
  /// 未知 taskId / 已终态 / 已暂停 ⇒ no-op，不抛异常。
  Future<void> pause(String taskId);

  /// 恢复**引擎已知且处于暂停**的任务（Android `TorrentHandle.resume()`；
  /// Windows aria2 `unpause`）。
  ///
  /// 未知或已释放的任务是 no-op：83 在恢复流程里先调本方法，没有效果时再
  /// `start(spec)` 等价重新开始。
  Future<void> resume(String taskId);

  /// 取消任务并释放会话/资源，**只释放引擎侧资源，不删除磁盘文件**
  /// （临时目录清理由 83 负责）。未知 taskId 是 no-op。
  Future<void> cancel(String taskId);

  /// 释放全部原生资源。
  ///
  /// **仅测试/显式清理使用，生产侧不调用**：Android 靠前台服务与进程生命周期，
  /// Windows 靠 `--stop-with-process=<dart pid>` 自动退出。调用之后本实例不可用，
  /// 再调 [start] 必须抛 [StateError]。
  Future<void> dispose();
}

/// 当前平台没有内置磁力引擎时的显式失败实现（iOS / macOS / Linux / 桌面测试等）。
///
/// 放在本文件而不是工厂里：83 的工厂要 import 平台实现，抽象层不能反向依赖它，
/// 给一个"永远不可用"的显式实现比返回 null 更容易定位问题——[isAvailable] 返回
/// false 让 UI 走禁用态，其余方法抛 [UnsupportedError] 把"没实现"暴露成明确异常
/// 而不是静默失败。`cancel/pause/resume` 也一并抛，便于 83 在工厂分派错误时
/// 看到真实原因。
class UnsupportedMagnetEngine implements MagnetEngine {
  const UnsupportedMagnetEngine();

  static const String message = '当前平台未内置磁力引擎';

  @override
  Future<bool> isAvailable() async => false;

  @override
  Future<Stream<MagnetEngineSnapshot>> start(MagnetTaskSpec spec) async {
    throw UnsupportedError(message);
  }

  @override
  Future<void> pause(String taskId) async {
    throw UnsupportedError(message);
  }

  @override
  Future<void> resume(String taskId) async {
    throw UnsupportedError(message);
  }

  @override
  Future<void> cancel(String taskId) async {
    throw UnsupportedError(message);
  }

  @override
  Future<void> dispose() async {
    throw UnsupportedError(message);
  }
}
