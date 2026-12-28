/// EH 种子（torrent）发现层的**纯模型与 gdata 解析**。
///
/// 本文件只依赖 `dart:` 与 [ResErrorCode]（`network/res.dart`），不碰 Dio、
/// 不碰 `EhNetwork`、不碰 Flutter 页面：解析口径可以脱离网络单独验证。
///
/// ## 三态判据（与 `eh_list_parsing.dart` 的"容器在却解析不出"同源）
///
/// gdata 响应在处理后必须落进且只落进下面三态之一，**不允许把"结构变了"
/// 伪装成"这个画廊没有种子"**：
///
/// 1. **没有种子**：`torrentcount <= 0`（或 `torrents` 缺失/空）⇒ 返回空列表，
///    调用方据此显示"暂无磁力种子"的禁用态。
/// 2. **有种子**：`torrentcount > 0` 且至少解析出 1 条合法种子 ⇒ 返回列表；
///    单条坏种子（hash 不是 40 位十六进制等）只跳过并计入 `skipped`，不影响整体。
/// 3. **结构不符 / 解析失败**：JSON 解不开、没有 `gmetadata`、`gmetadata` 为空、
///    响应与请求的 gid 不匹配，或 **`torrentcount > 0` 却一条合法种子都没解析出来**
///    ⇒ 抛 [EhTorrentParseException]（`ResErrorCode.parse`）。
///
/// ### 为什么 `torrentcount > 0` 却 0 条合法种子必须抛 rather than 返回空
///
/// 这两种"0 条"的成因完全不同：前者是站点数据正常（真的有画廊没被上传种子），
/// 后者只可能是解析口径失效（站点改了字段名/结构，或我们读错了键）。若后者也
/// 返回空列表，界面会显示"暂无种子"，用户以为作品没有资源，而我们永远不会知道
/// 自己的解析器已经坏了——这是 EH 列表页历史上反复踩过的坑（`022/027/034/035`
/// 的判据教训），故本层把"数据异常"升级成可见错误。
///
/// ## 错误码映射（与 `res.dart` 的分类口径一致）
///
/// - `ResErrorCode.parse`：响应到了但读不懂（JSON、结构、gid 不匹配、count 与条目矛盾）。
/// - `ResErrorCode.invalidArgument`：**gdata 条目自带 `error`**，最常见的是
///   `Key missing, or incorrect key provided.`（gid/token 非法）。站点已经明确
///   告诉我们"请求参数不对"，这既不是网络问题也不是解析问题，必须原样往上抛，
///   由 `getGalleryTorrents` 映射成同码的 `Res.error`，避免 84 把它显示成"暂无种子"。
library;

import 'dart:convert';

import 'package:picakeep/network/res.dart';

/// gdata 种子信息解析失败。
///
/// [errorCode] 默认 [ResErrorCode.parse]（结构读不懂）；请求参数被站点拒绝时
/// 由解析层显式置 [ResErrorCode.invalidArgument]。
class EhTorrentParseException implements Exception {
  EhTorrentParseException(this.message, {this.errorCode = ResErrorCode.parse});

  /// 可直接展示给用户的中文/站点原文。
  final String message;

  /// 供上层 `Res.error(..., errorCode:)` 原样透传的分类。
  final ResErrorCode errorCode;

  @override
  String toString() => 'EhTorrentParseException($errorCode): $message';
}

/// 单个种子的展示与下载信息（gdata `torrents[]` 的一项）。
///
/// 字段语义见 79 §4.2；除 [seeds]/[leechers]/[completes] 外全部来自 gdata。
/// 三个统计字段**未富化时必须是 null**，不能用 0 冒充（0 表示"实测无人做种"，
/// 与"我们没查"在 UI 上是两种信息）。
class EhTorrentInfo {
  const EhTorrentInfo({
    required this.hash,
    required this.name,
    required this.added,
    required this.torrentBytes,
    required this.contentBytes,
    this.seeds,
    this.leechers,
    this.completes,
  });

  /// 40 位十六进制 infohash，**统一小写**（上游大小写混用时归一，供 URL/btih 复用）。
  final String hash;

  /// 种子显示名（可含中日文、空格；trim 后为空时取 `'(未命名)'`）。
  final String name;

  /// unix 秒；缺失或坏值 = 0（UI 显示"时间未知"）。
  final int added;

  /// gdata `tsize`：种子文件本身大小（字节）。
  final int torrentBytes;

  /// gdata `fsize`：种子内内容总大小（字节）。
  final int contentBytes;

  /// P1 富化字段（`gallerytorrents.php`）；未富化为 null。
  final int? seeds;
  final int? leechers;
  final int? completes;

  /// 从 gdata 的单个 `torrents[]` 条目构造。
  ///
  /// [hash] 非法（不是 40 位十六进制）时抛 [EhTorrentParseException]（parse），
  /// 由 [parseGdataTorrents] 捕获并"跳过该条"——单条坏种子不影响同画廊其他种子。
  factory EhTorrentInfo.fromJson(Map<String, dynamic> json) {
    final rawHash = json['hash'];
    final hash = rawHash is String ? rawHash.trim().toLowerCase() : '';
    if (!_hashPattern.hasMatch(hash)) {
      throw EhTorrentParseException('种子 hash 非法（不是 40 位十六进制）');
    }
    final rawName = json['name'];
    final name = rawName is String ? rawName.trim() : '';
    return EhTorrentInfo(
      hash: hash,
      name: name.isEmpty ? '(未命名)' : name,
      added: _asInt(json['added']),
      torrentBytes: _asInt(json['tsize']),
      contentBytes: _asInt(json['fsize']),
      // 三个统计字段只由 P1 富化；gdata 不提供，保持 null。
      seeds: null,
      leechers: null,
      completes: null,
    );
  }

  /// 复制并覆盖部分字段（P1 富化统计 / 上层做展示副本时用）。
  EhTorrentInfo copyWith({
    String? hash,
    String? name,
    int? added,
    int? torrentBytes,
    int? contentBytes,
    int? seeds,
    int? leechers,
    int? completes,
  }) {
    return EhTorrentInfo(
      hash: hash ?? this.hash,
      name: name ?? this.name,
      added: added ?? this.added,
      torrentBytes: torrentBytes ?? this.torrentBytes,
      contentBytes: contentBytes ?? this.contentBytes,
      seeds: seeds ?? this.seeds,
      leechers: leechers ?? this.leechers,
      completes: completes ?? this.completes,
    );
  }

  @override
  String toString() => 'EhTorrentInfo($hash, $name, '
      'added=$added, torrentBytes=$torrentBytes, contentBytes=$contentBytes)';
}

final RegExp _hashPattern = RegExp(r'^[0-9a-f]{40}$');

/// 宽松整数解析：`int` / `num` / 数字字符串都接受，其余（含 null）一律 0。
///
/// gdata 的同一字段在不同响应/不同源里会以字符串或整数出现（实测 `torrentcount`
/// 为 `"4"`、`added` 为 `"1634958428"`，而文档示例又是整数），因此不做严格类型断言。
int _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? 0;
  return 0;
}

/// 解析 gdata（`{"method":"gdata",...}`）响应里的种子列表。
///
/// [expectedGid] 非空时校验 `gmetadata[0].gid`（本场景每次只查 1 个画廊），
/// 不一致说明拿到的不是这次请求的响应（缓存串号 / 代理改包），必须报 parse。
///
/// 返回值恒为列表（"没有种子"时为空列表）或抛 [EhTorrentParseException]，
/// 不返回 null（避免调用方把 null 和空当成两种语义各自处理）。
List<EhTorrentInfo> parseGdataTorrents(String body, {String? expectedGid}) {
  Object? decoded;
  try {
    decoded = jsonDecode(body);
  } catch (e) {
    throw EhTorrentParseException('种子列表响应不是合法 JSON：$e');
  }
  if (decoded is! Map) {
    throw EhTorrentParseException('种子列表响应顶层不是 JSON 对象');
  }

  final rawMeta = decoded['gmetadata'];
  if (rawMeta is! List || rawMeta.isEmpty) {
    // 顶层 error（如 method 不支持）原文并入 message，便于定位；分类仍是 parse：
    // 这是"请求/响应形态不对"，不是 gmetadata 条目里的 token 级拒绝。
    final topError = decoded['error'];
    final detail = topError == null ? '' : '（站点原文：$topError）';
    throw EhTorrentParseException('种子列表响应缺少 gmetadata$detail');
  }

  final entry = rawMeta.first;
  if (entry is! Map) {
    throw EhTorrentParseException('gmetadata 条目不是 JSON 对象');
  }

  // 条目级 error：站点明确判定 gid/token 非法，原样上抛 invalidArgument。
  final entryError = entry['error'];
  if (entryError != null && entryError.toString().trim().isNotEmpty) {
    throw EhTorrentParseException(
      entryError.toString().trim(),
      errorCode: ResErrorCode.invalidArgument,
    );
  }

  if (expectedGid != null && expectedGid.isNotEmpty) {
    final responseGid = _asInt(entry['gid']);
    final requested = int.tryParse(expectedGid);
    if (requested == null || responseGid != requested) {
      throw EhTorrentParseException(
        '种子列表响应与请求不匹配（期望 gid=$expectedGid，实际 gid=${entry['gid']}）',
      );
    }
  }

  final count = _asInt(entry['torrentcount']);
  final rawTorrents = entry['torrents'];
  final torrents = rawTorrents is List ? rawTorrents : const <Object?>[];

  final result = <EhTorrentInfo>[];
  var skipped = 0;
  for (final raw in torrents) {
    if (raw is! Map) {
      skipped++;
      continue;
    }
    try {
      result.add(EhTorrentInfo.fromJson(Map<String, dynamic>.from(raw)));
    } on EhTorrentParseException {
      // 单条坏种子只跳过：同画廊其他种子仍可用。
      skipped++;
    }
  }

  if (count <= 0) {
    // 站点说"没有种子"。若这一档下仍有可解析条目（字段漂移导致 count 落后），
    // 以实际条目为准返回，避免把可用资源判成无种子。
    return result;
  }
  if (result.isEmpty) {
    final skipNote = skipped > 0 ? '，跳过 $skipped 条非法条目' : '';
    throw EhTorrentParseException('种子列表结构不符（count=$count$skipNote）');
  }
  return result;
}
