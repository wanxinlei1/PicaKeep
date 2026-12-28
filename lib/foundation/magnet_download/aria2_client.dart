/// aria2 的 **JSON-RPC 客户端**（Windows 磁力下载引擎专用）。
///
/// ## 为什么用 HTTP JSON-RPC 而不是别的
///
/// aria2 1.37.0 的 RPC 协议是官方稳定接口：`--enable-rpc` 后在
/// `http://127.0.0.1:<port>/jsonrpc` 上收 JSON-RPC 2.0 请求。我们只在
/// loopback 上跑，密钥每次启动随机生成；aria2 作为**独立进程**运行，本
/// 库里没有任何原生链接（GPLv2 合规的前提）。
///
/// ## 分层
///
/// ```text
/// WindowsMagnetEngine ──> Aria2Client ──> Aria2Transport ──> Aria2HttpTransport(HTTP)
///                                              ^
///                                              └── 单测注入 fake，不联网
/// ```
///
/// 传输层只负责"把一次调用发出去并拿回**原始 JSON-RPC 响应对象**"（成功的响应
/// 是 `{"result": ...}`，失败是 `{"error": {"code": .., "message": ..}}`）；
/// 结果解析、错误码翻译、字段兜底都在 [Aria2Client] 与本文件的纯函数里，
/// 这样单测可以完全不碰 socket。
///
/// ## 事实基线（1.37.0 官方 RPC 指南）
///
/// - 第一个参数恒为 `"token:<secret>"`，由 [Aria2HttpTransport] 统一拼。
/// - `tellStatus` 的 `status` 只有 `active|waiting|paused|error|complete|removed`；
///   **BT 做种阶段仍是 `active`**，所以"完成"必须用
///   `completedLength == totalLength` 判定（见 `windows_magnet_engine.dart`）。
/// - 返回的数值字段可能是字符串（`"123"`），一律经 [aria2Int] 宽松解析。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// aria2 RPC / 传输层错误。
///
/// [code] 为 aria2 官方错误码（1/3/6/9/24/26/27/32 等）；传输层自身错误用
/// 负数码表示，避免与官方码混淆：
/// - `-1` 连接失败 / 超时
/// - `-2` HTTP 状态码非 200
/// - `-3` 响应不是合法 JSON 对象
/// - `-4` 响应缺少 `result` 或格式不符
class Aria2RpcException implements Exception {
  const Aria2RpcException(this.code, this.message);

  final int code;
  final String message;

  @override
  String toString() => 'Aria2RpcException($code): $message';
}

/// RPC 传输注入点：发出一次 JSON-RPC 调用，返回**原始响应对象**。
///
/// [method] 是 `aria2.addUri` 这类方法名；[params] 是**不含** `token:` 前缀的
/// 业务参数（认证参数由传输层加）。单测用假实现记录调用并回放固定响应。
typedef Aria2Transport = Future<Map<String, Object?>> Function(
  String method,
  List<Object?> params,
);

/// 把 aria2 返回的宽松数值（`int` / 数字字符串 / `null`）转成 [int]。
///
/// aria2 的 `totalLength`、`completedLength`、`connections` 等字段在实响应里
/// 是字符串；坏值一律按 0 处理，不让一个字段毁掉整帧快照。
int aria2Int(Object? v) => int.tryParse(v?.toString().trim() ?? '') ?? 0;

/// 把 aria2 官方错误码翻译成中文提示；未知码保留原始 message。
///
/// 错误码表来自 aria2 1.37.0 文档（`EXIT CODE` / `aria2.tellStatus.errorCode`）。
String aria2ErrorMessage(int code, String? message) {
  final detail = (message ?? '').trim();
  final suffix = detail.isEmpty ? '' : '（$detail）';
  switch (code) {
    case 1:
      return '磁力引擎未知错误$suffix';
    case 3:
      return '资源未找到，种子可能已失效$suffix';
    case 6:
      return '网络问题，暂时无法连接 tracker 或 peer$suffix';
    case 9:
      return '磁盘空间不足$suffix';
    case 24:
      return '下载源要求认证，当前无法访问$suffix';
    case 26:
      return '种子文件损坏或格式不正确$suffix';
    case 27:
      return '磁力链接无效$suffix';
    case 32:
      return '数据校验失败，文件可能已损坏$suffix';
    default:
      return detail.isEmpty
          ? '磁力引擎错误（code=$code）'
          : '磁力引擎错误（code=$code）：$detail';
  }
}

/// `tellStatus` 固定请求的字段列表。
///
/// 只列已核实可安全请求的字段：`numSeeders` / `seeder` / `bittorrent` 尚未在
/// 1.37.0 上复核（82 计划 §8"API 不确定点"），先不放进固定列表。
const List<String> aria2StatusKeys = <String>[
  'gid',
  'status',
  'totalLength',
  'completedLength',
  'uploadLength',
  'downloadSpeed',
  'uploadSpeed',
  'connections',
  'infoHash',
  'errorCode',
  'errorMessage',
  'dir',
  'files',
];

/// aria2 JSON-RPC 客户端。
///
/// 只做"协议层"的事情：拼参数、发请求、解析 `result`/`error`、把错误变成
/// [Aria2RpcException]。不做轮询、不管理进程、不映射 [MagnetEngineState]——
/// 那些在 `windows_magnet_engine.dart`。
class Aria2Client {
  Aria2Client({
    required this.port,
    required this.secret,
    Aria2Transport? transport,
  }) {
    if (transport != null) {
      _transport = transport;
    } else {
      final http = Aria2HttpTransport(port: port, secret: secret);
      _http = http;
      _transport = http.send;
    }
  }

  /// RPC 端口（仅 loopback）。
  final int port;

  /// RPC 密钥；每次启动随机生成，从不写日志。
  final String secret;

  Aria2HttpTransport? _http;
  late final Aria2Transport _transport;

  /// 释放默认 HTTP 连接池（注入 transport 时是 no-op）。
  void close() => _http?.close();

  /// `aria2.addUri`：添加磁力，返回任务 gid。
  Future<String> addMagnet(String magnetUri, Map<String, String> options) async {
    final result = await _call('aria2.addUri', <Object?>[
      <String>[magnetUri],
      options,
    ]);
    return _requireGid(result);
  }

  /// `aria2.addTorrent`：添加 `.torrent` 字节（base64 传入），返回任务 gid。
  Future<String> addTorrent(
    Uint8List torrentBytes,
    Map<String, String> options,
  ) async {
    final result = await _call('aria2.addTorrent', <Object?>[
      base64Encode(torrentBytes),
      const <String>[],
      options,
    ]);
    return _requireGid(result);
  }

  /// `aria2.tellStatus`：查询任务状态。
  Future<Map<String, Object?>> tellStatus(String gid) async {
    final result = await _call('aria2.tellStatus', <Object?>[
      gid,
      aria2StatusKeys,
    ]);
    if (result is Map) {
      return <String, Object?>{
        for (final entry in result.entries) entry.key.toString(): entry.value,
      };
    }
    throw const Aria2RpcException(-4, 'aria2.tellStatus 返回格式不正确');
  }

  /// `aria2.pause`：暂停任务（保留会话与文件）。
  Future<void> pause(String gid) async {
    await _call('aria2.pause', <Object?>[gid]);
  }

  /// `aria2.unpause`：恢复任务。
  Future<void> unpause(String gid) async {
    await _call('aria2.unpause', <Object?>[gid]);
  }

  /// `aria2.remove`：立即停止并移除任务（会话内）。
  Future<void> remove(String gid) async {
    await _call('aria2.remove', <Object?>[gid]);
  }

  /// `aria2.removeDownloadResult`：清理已结束任务的结果记录。
  Future<void> removeDownloadResult(String gid) async {
    await _call('aria2.removeDownloadResult', <Object?>[gid]);
  }

  /// `aria2.shutdown`：让 aria2 进程退出（异步 flush）。
  Future<void> shutdown() async {
    await _call('aria2.shutdown', const <Object?>[]);
  }

  /// `aria2.getVersion` 的完整响应（含 `enabledFeatures`，用于确认支持 BitTorrent）。
  Future<Map<String, Object?>> getVersionInfo() async {
    final result = await _call('aria2.getVersion', const <Object?>[]);
    if (result is Map) {
      return <String, Object?>{
        for (final entry in result.entries) entry.key.toString(): entry.value,
      };
    }
    throw const Aria2RpcException(-4, 'aria2.getVersion 返回格式不正确');
  }

  /// `aria2.getVersion` 的版本号（就绪探活用；拿不到时返回空串）。
  Future<String> getVersion() async {
    final info = await getVersionInfo();
    return info['version']?.toString() ?? '';
  }

  Future<Object?> _call(String method, List<Object?> params) async {
    final Map<String, Object?> response;
    try {
      response = await _transport(method, params);
    } on Aria2RpcException {
      rethrow;
    } catch (e) {
      throw Aria2RpcException(-1, '调用 aria2 失败：$e');
    }

    final error = response['error'];
    if (error != null) {
      if (error is Map) {
        throw Aria2RpcException(
          aria2Int(error['code']),
          error['message']?.toString() ?? 'aria2 返回了未说明的错误',
        );
      }
      throw Aria2RpcException(-4, 'aria2 返回了无法解析的错误：$error');
    }

    if (!response.containsKey('result')) {
      throw const Aria2RpcException(-4, 'aria2 响应缺少 result 字段');
    }
    return response['result'];
  }

  String _requireGid(Object? result) {
    final gid = result?.toString().trim() ?? '';
    if (gid.isEmpty) {
      throw const Aria2RpcException(-4, 'aria2 未返回任务 gid');
    }
    return gid;
  }
}

/// 默认传输实现：`HttpClient` POST `http://127.0.0.1:<port>/jsonrpc`。
///
/// 只监听 loopback（aria2 启动参数 `--rpc-listen-all=false` 已锁死）；
/// 连接与响应都 5s 超时，避免 UI 侧被一次挂起的 RPC 卡死。
class Aria2HttpTransport {
  Aria2HttpTransport({
    required this.port,
    required this.secret,
    Duration timeout = const Duration(seconds: 5),
  }) : _timeout = timeout;

  final int port;
  final String secret;
  final Duration _timeout;

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);

  int _nextId = 1;

  Future<Map<String, Object?>> send(
    String method,
    List<Object?> params,
  ) async {
    final id = (_nextId++).toString();
    final body = jsonEncode(<String, Object?>{
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': <Object?>['token:$secret', ...params],
    });

    HttpClientRequest request;
    try {
      request = await _client
          .postUrl(Uri.parse('http://127.0.0.1:$port/jsonrpc'))
          .timeout(_timeout);
    } on TimeoutException {
      throw Aria2RpcException(-1, '连接 aria2 服务超时（127.0.0.1:$port）');
    } catch (e) {
      throw Aria2RpcException(-1, '连接 aria2 服务失败：$e');
    }

    request.headers.contentType = ContentType.json;
    request.write(body);

    final HttpClientResponse response;
    try {
      response = await request.close().timeout(_timeout);
    } on TimeoutException {
      throw const Aria2RpcException(-1, '等待 aria2 服务响应超时');
    } catch (e) {
      throw Aria2RpcException(-1, '读取 aria2 服务响应失败：$e');
    }

    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw Aria2RpcException(-2, 'aria2 服务返回 HTTP ${response.statusCode}');
    }

    final text = await response.transform(utf8.decoder).join().timeout(_timeout);
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      throw const Aria2RpcException(-3, 'aria2 服务返回了非法 JSON');
    }
    if (decoded is! Map) {
      throw const Aria2RpcException(-3, 'aria2 服务返回的 JSON 不是对象');
    }
    return <String, Object?>{
      for (final entry in decoded.entries) entry.key.toString(): entry.value,
    };
  }

  /// 关闭底层连接池。
  void close() => _client.close(force: true);
}
