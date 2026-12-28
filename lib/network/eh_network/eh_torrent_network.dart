/// EH 种子（torrent）的网络层：地址生成 + gdata 查询 + `.torrent` 字节下载。
///
/// ## 三层白名单（缺一不可，79 §4.6）
///
/// 1. **入参**：`gid` / `token` / `hash` 先过正则（[parseGalleryIdentity] 的产物
///    也要过同一套校验）；不合规直接 `ArgumentError` / `Res.error(invalidArgument)`，
///    **不发 HTTP**。
/// 2. **URL/URI**：本文件的 [torrentUrlFor] / [magnetUriFor] 是**唯一**地址生成入口。
///    `.torrent` 的 host 固定 `ehtracker.org`（不接受子域/端口），且下载时
///    `followRedirects: false`——被重定向一律按失败处理，避免跟踪链把请求带去别处。
///    magnet 只允许 `xt=urn:btih:<40hex>` + `dn=` + 固定白名单的 `tr=`（ehtracker
///    http/https + 内置公共 tracker 常量），不从外部字符串拼装（外部输入没有
///    机会塞自定义 tracker 或 scheme）。
/// 3. **引擎交接**：`hash` 由本层小写归一后作为 `expectedInfoHash` 交给磁力引擎，
///    由引擎和原生 infohash 比对（80 只负责"给的 hash 与 gdata 一致"，不算 infohash）。
///
/// ## `.torrent` URL 是**合成**地址，没有官方文档承诺
///
/// 站点只下发 `hash`，不直接下发 `.torrent` 链接（[ehwiki API]）。本文件按
/// `https://ehtracker.org/get/<gid>/<infohash40>.torrent` 拼接，该形态来自
/// EHTracker 的公开实践（EhViewer `EhUrl.getTorrentUrl` 同款），**不是**官方
/// 承诺的稳定接口。执行期已用真实 gid 联网抽样确认（详见 80 计划 §11 回写）：
/// 有效种子返回 200 + bencode；**已失效种子返回的也是 HTTP 200，但正文是 75 字节
/// 的纯文本 `The torrent file could not be found...`**——所以 [downloadTorrentFile]
/// 必须做 bencode 头校验，不能只看状态码。
///
/// [ehwiki API]: https://ehwiki.org/wiki/API
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:picakeep/network/app_dio.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_torrent_models.dart';
import 'package:picakeep/network/res.dart';

/// gdata 的默认单次查询上限（站点限 25 条/请求）；本场景每次只查 1 个画廊，
/// 该口径仅作注释说明，不参与请求构造。
final RegExp _gidPattern = RegExp(r'^[0-9]{1,10}$');
final RegExp _tokenPattern = RegExp(r'^[0-9a-zA-Z]{1,16}$');
final RegExp _hashPattern = RegExp(r'^[0-9a-fA-F]{40}$');

void _requireGid(String gid) {
  if (!_gidPattern.hasMatch(gid)) {
    throw ArgumentError.value(gid, 'gid', '必须是 1~10 位数字');
  }
}

void _requireHash(String hash) {
  if (!_hashPattern.hasMatch(hash)) {
    throw ArgumentError.value(hash, 'hash', '必须是 40 位十六进制 infohash');
  }
}

/// EH 种子发现网络层。
///
/// 无状态、可随手 `new`：内部共用 [EhNetwork] 单例（同一把 CookieJar 与
/// `dioFactoryOverride` 测试接缝）。**唯一 static 成员是 [parseGalleryIdentity]**，
/// 其余都是实例方法——83/84 按 `EhTorrentNetwork.parseGalleryIdentity(link)` 静态
/// 调用，其余按 `EhTorrentNetwork().xxx(...)` 实例调用。
class EhTorrentNetwork {
  /// 从画廊链接里拆出 `gid` 与 `token`；不匹配返回 null。
  ///
  /// 规则与 `get_gallery_id.dart` 的 `'${gid}-${token}'` **同源**
  /// （`/g/(\d+)/([0-9a-z]+)`），只是这里保留两段而不是拼成字符串。之所以不直接
  /// 复用 `getGalleryId` 再 split：那个函数在匹配失败时会**原样返回入参**，
  /// split 后得到的"gid"可能是一个 URL，容易在后续被误当成合法 id；
  /// 这里用 null 明确表达"这不是一个画廊链接"。
  static ({String gid, String token})? parseGalleryIdentity(String link) {
    final match = RegExp(r'/g/(\d+)/([0-9a-z]+)').firstMatch(link);
    if (match == null) return null;
    return (gid: match.group(1)!, token: match.group(2)!);
  }

  /// 生成 `.torrent` 下载地址（固定 host、hash 小写）。
  ///
  /// 入参非法抛 [ArgumentError]；本方法是"地址只能从合法零件拼出来"的唯一入口。
  String torrentUrlFor(String gid, String hash) {
    _requireGid(gid);
    _requireHash(hash);
    return 'https://ehtracker.org/get/$gid/${hash.toLowerCase()}.torrent';
  }

  /// 内置公共 tracker（固定白名单，拼在 ehtracker announce 之后）。
  ///
  /// 背景：ehtracker 的 announce 在国内网络/代理下可能不可达；只带它时磁力会
  /// 永远停在「获取种子信息」（metadata 阶段找不到 peer）。公共 tracker 走
  /// TCP/UDP，能补 peer 发现。**固定常量、不接受外部输入，安全边界不变。**
  static const List<String> publicTrackers = <String>[
    'udp://tracker.opentrackr.org:1337/announce',
    'udp://open.stealth.si:80/announce',
    'udp://tracker.torrent.eu.org:451/announce',
    'udp://exodus.desync.com:6969/announce',
    'udp://tracker.openbittorrent.com:6969/announce',
    'http://tracker.opentrackr.org:1337/announce',
    'https://tracker.tamersunion.org:443/announce',
    'https://opentracker.i2p.rocks:443/announce',
  ];

  /// 生成 magnet URI：`xt=urn:btih:<hash>` + `dn=<name>` + 多个 `tr=<announce>`。
  ///
  /// - `dn` 用 [Uri.encodeComponent]（空格是 `%20`，不是表单编码的 `+`），
  ///   保证中文/空格/方括号原样还原；
  /// - `name` trim 后为空时用 hash 前 12 位兜底（magnet 不允许空 dn，部分客户端
  ///   会把空 dn 当成非法输入）；
  /// - tracker 固定为「ehtracker http/https + [publicTrackers]」，全部来自
  ///   常量白名单，不从外部字符串拼装。
  String magnetUriFor(String gid, String name, String hash) {
    _requireGid(gid);
    _requireHash(hash);
    final normalizedHash = hash.toLowerCase();
    final trimmedName = name.trim();
    final displayName = trimmedName.isEmpty
        ? normalizedHash.substring(0, 12)
        : trimmedName;
    final trackers = <String>[
      'http://ehtracker.org/$gid/announce',
      'https://ehtracker.org/$gid/announce',
      ...publicTrackers,
    ];
    final buffer = StringBuffer()
      ..write('magnet:?xt=urn:btih:$normalizedHash')
      ..write('&dn=${Uri.encodeComponent(displayName)}');
    for (final tracker in trackers) {
      buffer.write('&tr=${Uri.encodeComponent(tracker)}');
    }
    return buffer.toString();
  }

  /// 查询某个画廊的种子列表。
  ///
  /// 请求体形状（79 §4.3）：`{'method':'gdata','gidlist':[[int, token]], 'namespace':1}`
  /// —— `gid` 必须是 **int**（站点对字符串 gid 返回 `Key missing`）。
  ///
  /// 错误透传：`apiRequest` 的 `errorCode/statusCode` 原样转发；解析层抛出的
  /// [EhTorrentParseException] 按其 `errorCode` 映射（非法 token 条目 =
  /// `invalidArgument`、结构异常 = `parse`）。
  Future<Res<List<EhTorrentInfo>>> getGalleryTorrents(
    String gid,
    String token, {
    String? galleryLink,
  }) async {
    // 参数非法在发请求前就返回，避免把明显错误的 id 打到站点上（也便于测试断言"零请求"）。
    if (!_gidPattern.hasMatch(gid)) {
      return Res.error('画廊 gid 非法：$gid', errorCode: ResErrorCode.invalidArgument);
    }
    if (!_tokenPattern.hasMatch(token)) {
      return Res.error('画廊 token 非法：$token',
          errorCode: ResErrorCode.invalidArgument);
    }
    final gidInt = int.tryParse(gid);
    if (gidInt == null) {
      return Res.error('画廊 gid 非法：$gid', errorCode: ResErrorCode.invalidArgument);
    }

    final res = await EhNetwork().apiRequest(
      {
        'method': 'gdata',
        'gidlist': [
          [gidInt, token],
        ],
        'namespace': 1,
      },
      galleryLink: galleryLink,
    );
    if (res.error) return Res.fromErrorRes(res);

    try {
      return Res(parseGdataTorrents(res.data, expectedGid: gid));
    } on EhTorrentParseException catch (e) {
      return Res.error(e.message, errorCode: e.errorCode);
    }
  }

  /// 下载 `.torrent` 字节（不做 bencode 解析，只做"明显不是 torrent"的拦截）。
  ///
  /// - 头：`User-Agent: EhNetwork.ehUA` + `Referer: https://e-hentai.org/`
  ///   （ehtracker 可能校验 UA/Referer）；
  /// - `followRedirects: false`：3xx 一律按失败处理（白名单刻意要求）；
  /// - 200 但首字节不是 `d`、或长度 < 50、或前 4KB 里没有 `announce` ⇒ `parse`。
  ///   实测**已失效的种子同样返回 200**（75 字节纯文本），只靠状态码会把它当成成功。
  Future<Res<Uint8List>> downloadTorrentFile(String gid, String hash) async {
    if (!_gidPattern.hasMatch(gid)) {
      return Res.error('画廊 gid 非法：$gid', errorCode: ResErrorCode.invalidArgument);
    }
    if (!_hashPattern.hasMatch(hash)) {
      return Res.error('种子 hash 非法：$hash', errorCode: ResErrorCode.invalidArgument);
    }

    final url = torrentUrlFor(gid, hash);
    final options = BaseOptions(
      responseType: ResponseType.bytes,
      // 白名单要求：绝不跟随重定向（防止跟踪链/镜像把请求带去未授权 host）。
      followRedirects: false,
      // 只把 200 视为成功；3xx/403/404 统一走 badResponse 分支。
      validateStatus: (status) => status == 200,
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 60),
      headers: {
        'user-agent': EhNetwork.ehUA,
        'referer': 'https://e-hentai.org/',
      },
    );
    // 与 `apiRequest` / `post` 同一把测试接缝：override 为 null 时行为与线上一致。
    // `dioFactoryOverride` 标了 `@visibleForTesting`，但它是 80 计划唯一授权的
    // 存量接缝（79 §4.3 明确要求两个 HTTP 方法都复用它）——本文件作为同包网络层
    // 必须复用这同一把闸，不能另开第二处 override，故此处显式忽略该 lint。
    // ignore: invalid_use_of_visible_for_testing_member
    final dio = EhNetwork().dioFactoryOverride?.call(options) ?? logDio(options);

    try {
      final res = await dio.get<List<int>>(url);
      final bytes = Uint8List.fromList(res.data ?? const <int>[]);
      final problem = _torrentHeaderProblem(bytes);
      if (problem != null) {
        return Res.error('种子文件格式异常：$problem', errorCode: ResErrorCode.parse);
      }
      return Res(bytes);
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      final String message;
      if (e.type == DioExceptionType.badResponse) {
        if (status != null && status >= 300 && status < 400) {
          message = '种子文件被重定向，已中止（HTTP $status）';
        } else {
          message = '种子文件下载失败（HTTP ${status ?? '未知'}）';
        }
      } else if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout) {
        message = '种子文件下载超时：${e.message ?? '网络异常'}';
      } else {
        message = '种子文件下载失败：${e.message ?? e.type.name}';
      }
      return Res.error(message, errorCode: ResErrorCode.network, statusCode: status);
    } catch (e) {
      return Res.error('种子文件下载失败：$e', errorCode: ResErrorCode.network);
    }
  }

  /// 返回 null 表示"看起来是 torrent"；否则返回一句中文原因。
  ///
  /// 只解码前 4KB 检查 `announce`：bencode 字典按 key 字典序排列，`announce`
  /// 属于最靠前的几个键（实测前 600 字节内），而后面往往是体积很大的 `pieces`
  /// 二进制——全量 `utf8.decode` 既慢又可能在非法字节上出问题。
  String? _torrentHeaderProblem(Uint8List bytes) {
    if (bytes.length < 50) {
      return '内容过短（${bytes.length} 字节）';
    }
    if (bytes[0] != 0x64) {
      // 'd' = bencode 字典起始；HTML 错误页/纯文本会命中这里。
      return '首字节不是 bencode 字典（0x${bytes[0].toRadixString(16)}）';
    }
    final headLength = bytes.length < 4096 ? bytes.length : 4096;
    final head = utf8.decode(bytes.sublist(0, headLength), allowMalformed: true);
    if (!head.contains('announce')) {
      return '缺少 announce 字段';
    }
    return null;
  }
}
