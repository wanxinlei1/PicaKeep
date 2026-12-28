/// `eh_torrent_network.dart` 的端到端夹具测试（计划 80 步骤 3/5）。
///
/// **全程不联网**：所有 HTTP 都经 [EhNetwork.dioFactoryOverride] 挂 [ _Wire ]
/// 回放，未配置的 host/path 一律返回 599 并记录——任何意外外呼都会让对应用例
/// 在 `_expectNoUnexpectedCalls` 处失败，而不是悄悄打到真实站点。
///
/// 这里锁的是三件上层（83/84）真正依赖的事：
/// 1. `apiRequest` 确实走了 `dioFactoryOverride`（P0-6 那一行改造）；
/// 2. gdata 请求体的形状（`gidlist[0][0]` 必须是 **int**，`namespace==1`）；
/// 3. `.torrent` 下载的 UA/Referer/禁重定向，以及"200 也可能是错误页"的 bencode 拦截。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_torrent_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:sqlite3/open.dart';

/// `App.init` 即便传了 `dataPathOverride` 也仍要先解析 cachePath。
class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

/// 未配置的请求一律 599 + 记录，保证"测试只通过回放"。
const int _unexpectedStatus = 599;

class _Wire implements HttpClientAdapter {
  _Wire({
    this.apiJson,
    this.torrentBytes,
    this.torrentStatus = 200,
    this.throwError,
  });

  /// `/api.php` 的响应体；null 表示该路径未配置。
  final String? apiJson;

  /// `/get/...torrent` 的响应字节；null 表示该路径未配置。
  final List<int>? torrentBytes;

  /// `/get/...torrent` 的状态码（302 场景用）。
  final int torrentStatus;

  /// 非 null 时 `fetch` 直接抛出（模拟连接错误）。
  final Object? throwError;

  final List<RequestOptions> requests = [];
  final List<String> unexpected = [];

  /// wire 上真正发送的请求体（解码后的 UTF-8 文本）；GET 为 null。
  String? lastBodyText;

  @override
  Future<ResponseBody> fetch(
    RequestOptions request,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) async {
    requests.add(request);
    if (body != null) {
      final chunks = <int>[];
      await for (final chunk in body) {
        chunks.addAll(chunk);
      }
      lastBodyText = chunks.isEmpty ? null : utf8.decode(chunks);
    }
    if (throwError != null) {
      throw throwError!;
    }

    final path = request.uri.path;
    if (path == '/api.php' && apiJson != null) {
      return ResponseBody.fromString(
        apiJson!,
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json; charset=utf-8'],
        },
      );
    }
    if (path.startsWith('/get/') && torrentBytes != null) {
      return ResponseBody.fromBytes(torrentBytes!, torrentStatus);
    }
    unexpected.add('${request.method} ${request.uri}');
    return ResponseBody.fromString('unexpected request', _unexpectedStatus);
  }

  @override
  void close({bool force = false}) {}
}

/// 大小写不敏感地取请求头（dio 会保留调用方写的大小写）。
String? _header(RequestOptions request, String name) {
  for (final entry in request.headers.entries) {
    if (entry.key.toLowerCase() == name) {
      return entry.value?.toString();
    }
  }
  return null;
}

/// 构造一段"看起来是 torrent"的最小 bencode（首字节 `d`、含 announce、长度 > 50）。
List<int> _fakeTorrentBytes() {
  final body = 'd8:announce20:http://ehtracker.org3:foo4:teste';
  return utf8.encode(body) + List<int>.filled(60, 0x30);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late List<String> originalSettings;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;
  late _Wire wire;

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    root = Directory.systemTemp.createTempSync('eh_torrent_network_');
    PathProviderPlatform.instance = _Paths(root.path);
    await App.init(dataPathOverride: '${root.path}/data');
    originalSettings = List<String>.of(appdata.settings);
    // 显式选表站（settings[20]=='0'），否则里站路径会让 api 地址不可预期。
    appdata.settings[20] = '0';
  });

  tearDownAll(() async {
    EhNetwork().dioFactoryOverride = null;
    EhNetwork().cookieJar.dispose();
    appdata.settings = originalSettings;
    PathProviderPlatform.instance = originalPaths;
    await root.delete(recursive: true);
  });

  tearDown(() => EhNetwork().dioFactoryOverride = null);

  void _expectNoUnexpectedCalls() {
    expect(wire.unexpected, isEmpty,
        reason: '出现了未配置的真实外呼：${wire.unexpected.join(', ')}');
  }

  group('地址生成与白名单', () {
    test('parseGalleryIdentity 是 static 且能拆出 gid/token', () {
      final parsed = EhTorrentNetwork.parseGalleryIdentity(
          'https://e-hentai.org/g/2231376/a7584a5932/');
      expect(parsed, isNotNull);
      expect(parsed!.gid, '2231376');
      expect(parsed.token, 'a7584a5932');
    });

    test('parseGalleryIdentity 对非画廊链接返回 null', () {
      expect(EhTorrentNetwork.parseGalleryIdentity('https://e-hentai.org/'),
          isNull);
      expect(EhTorrentNetwork.parseGalleryIdentity('not a link'), isNull);
    });

    test('torrentUrlFor 精确等于固定的 ehtracker 地址（hash 小写）', () {
      final url = EhTorrentNetwork().torrentUrlFor(
          '2231376', '25198CCC3CD88393897AA5C630EB95D5EC4F695E');
      expect(url,
          'https://ehtracker.org/get/2231376/25198ccc3cd88393897aa5c630eb95d5ec4f695e.torrent');
    });

    test('magnetUriFor 含 ehtracker + 公共 tracker 白名单（%20 而非 +）', () {
      final uri = EhTorrentNetwork().magnetUriFor(
        '2231376',
        '[Gentsuki] A.zip',
        '25198ccc3cd88393897aa5c630eb95d5ec4f695e',
      );
      expect(
        uri,
        startsWith(
          'magnet:?xt=urn:btih:25198ccc3cd88393897aa5c630eb95d5ec4f695e'
          '&dn=%5BGentsuki%5D%20A.zip',
        ),
      );
      expect(uri,
          contains('&tr=http%3A%2F%2Fehtracker.org%2F2231376%2Fannounce'));
      expect(uri,
          contains('&tr=udp%3A%2F%2Ftracker.opentrackr.org%3A1337%2Fannounce'));
      expect(uri, contains('%20'));
      expect(uri, isNot(contains('+')),
          reason: 'dn 必须用 encodeComponent，不能是表单编码的 +');
      expect(
        'tr='.allMatches(uri).length,
        2 + EhTorrentNetwork.publicTrackers.length,
        reason: 'ehtracker http/https + 公共 tracker 白名单，全部是固定常量',
      );
    });

    test('magnetUriFor 空 name 用 hash 前 12 位兜底', () {
      final uri = EhTorrentNetwork()
          .magnetUriFor('2231376', '   ', '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
      expect(uri, contains('dn=25198ccc3cd8'));
    });

    test('非法 gid / token / hash ⇒ ArgumentError', () {
      final network = EhTorrentNetwork();
      expect(() => network.torrentUrlFor('12/3', '0' * 40), throwsArgumentError);
      // 39 位 hash
      expect(() => network.torrentUrlFor('2231376', '25198ccc3cd88393897aa5c630eb95d5ec4f695'),
          throwsArgumentError);
      expect(() => network.torrentUrlFor('2231376', 'zzzz'), throwsArgumentError);
      expect(() => network.magnetUriFor('2231376', 'n', 'short'), throwsArgumentError);
      expect(() => network.magnetUriFor('', 'n', '0' * 40), throwsArgumentError);
    });
  });

  group('getGalleryTorrents', () {
    test('请求体 gidlist[0][0] 是 int、namespace=1；返回 2 条', () async {
      wire = _Wire(
        apiJson: '{"gmetadata":[{"gid":2231376,"torrentcount":"5","torrents":['
            '{"hash":"25198ccc3cd88393897aa5c630eb95d5ec4f695e","added":"1634958428","name":"[Gentsuki] A.zip","tsize":"12256","fsize":"310511523"},'
            '{"hash":"8e335d09dcb6600bb5bc18eb636bc84cb89703a2","added":1645552636,"name":"B 中文 名字.zip","tsize":75407,"fsize":376744038}'
            ']}]}',
      );
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork()
          .getGalleryTorrents('2231376', 'a7584a5932');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data, hasLength(2));
      expect(res.data[0].hash, '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
      expect(res.data[1].name, 'B 中文 名字.zip');

      expect(wire.requests, hasLength(1));
      final request = wire.requests.single;
      expect(request.method, 'POST');
      expect(request.uri.path, '/api.php');
      final body = jsonDecode(wire.lastBodyText!) as Map<String, dynamic>;
      expect(body['method'], 'gdata');
      expect(body['namespace'], 1);
      final gidlist = body['gidlist'] as List;
      expect(gidlist, hasLength(1));
      expect(gidlist[0], hasLength(2));
      expect(gidlist[0][0], isA<int>(),
          reason: 'gid 必须是 int，站点对字符串返回 Key missing');
      expect(gidlist[0][0], 2231376);
      expect(gidlist[0][1], 'a7584a5932');
      _expectNoUnexpectedCalls();
    });

    test('无种子：返回成功 + 空列表 + errorCode 为 null', () async {
      wire = _Wire(
          apiJson: '{"gmetadata":[{"gid":1,"torrentcount":"0","torrents":[]}]}');
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork().getGalleryTorrents('1', 'a7584a5932');
      expect(res.error, isFalse);
      expect(res.data, isEmpty);
      expect(res.errorCode, isNull);
      _expectNoUnexpectedCalls();
    });

    test('参数非法（gid 含斜杠 / 非 hex token）⇒ invalidArgument 且零请求', () async {
      wire = _Wire(apiJson: '{}');
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final badGid =
          await EhTorrentNetwork().getGalleryTorrents('12/3', 'a7584a5932');
      expect(badGid.error, isTrue);
      expect(badGid.errorCode, ResErrorCode.invalidArgument);

      final badToken =
          await EhTorrentNetwork().getGalleryTorrents('2231376', 'token-with-dash');
      expect(badToken.error, isTrue);
      expect(badToken.errorCode, ResErrorCode.invalidArgument);

      expect(wire.requests, isEmpty, reason: '参数非法不得发 HTTP');
      _expectNoUnexpectedCalls();
    });

    test('结构不符（count>0 却 0 条合法）⇒ parse 原样透传', () async {
      wire = _Wire(
          apiJson:
              '{"gmetadata":[{"gid":1,"torrentcount":"2","torrents":[{"name":"x"},{"name":"y"}]}]}');
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork().getGalleryTorrents('1', 'a7584a5932');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, contains('count=2'));
      _expectNoUnexpectedCalls();
    });

    test('gdata 条目带站点 error（非法 token）⇒ invalidArgument', () async {
      wire = _Wire(
          apiJson:
              '{"gmetadata":[{"gid":1,"error":"Key missing, or incorrect key provided."}]}');
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork().getGalleryTorrents('1', 'a7584a5932');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.invalidArgument);
      expect(res.errorMessage, contains('Key missing, or incorrect key provided.'));
      _expectNoUnexpectedCalls();
    });

    test('apiRequest 的 DioException 透传为 error（不吞成 parse）', () async {
      wire = _Wire(
        throwError: DioException(
          requestOptions: RequestOptions(path: 'https://api.e-hentai.org/api.php'),
          type: DioExceptionType.connectionError,
          message: '连接失败',
        ),
      );
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork().getGalleryTorrents('1', 'a7584a5932');
      expect(res.error, isTrue);
      expect(res.errorCode, isNot(ResErrorCode.parse));
      _expectNoUnexpectedCalls();
    });
  });

  group('downloadTorrentFile', () {
    test('200 + 合法 bencode ⇒ 成功且长度一致；UA/Referer/禁重定向', () async {
      final bytes = _fakeTorrentBytes();
      wire = _Wire(torrentBytes: bytes);
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork()
          .downloadTorrentFile('2231376', '25198ccc3cd88393897aa5c630eb95d5ec4f695e');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data.length, bytes.length);

      final request = wire.requests.single;
      expect(request.method, 'GET');
      expect(request.uri.host, 'ehtracker.org');
      expect(request.uri.path,
          '/get/2231376/25198ccc3cd88393897aa5c630eb95d5ec4f695e.torrent');
      expect(_header(request, 'user-agent'), EhNetwork.ehUA);
      expect(_header(request, 'referer'), 'https://e-hentai.org/');
      expect(request.followRedirects, isFalse,
          reason: '白名单要求绝不跟随重定向');
      expect(request.responseType, ResponseType.bytes);
      _expectNoUnexpectedCalls();
    });

    test('302 ⇒ 失败（不跟随），文案说明被重定向', () async {
      wire = _Wire(torrentBytes: const [], torrentStatus: 302);
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork()
          .downloadTorrentFile('2231376', '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.network);
      expect(res.errorMessage, contains('重定向'));
      expect(res.statusCode, 302);
      _expectNoUnexpectedCalls();
    });

    test('200 + HTML 错误页 ⇒ parse（"已失效种子也返回 200"）', () async {
      wire = _Wire(
        torrentBytes:
            utf8.encode('The torrent file could not be found. Most likely it is no longer available.'),
      );
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork()
          .downloadTorrentFile('2231376', '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      _expectNoUnexpectedCalls();
    });

    test('首字节是 d 但太短 ⇒ parse', () async {
      wire = _Wire(torrentBytes: utf8.encode('d8:announce'));
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork()
          .downloadTorrentFile('2231376', '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, contains('过短'));
      _expectNoUnexpectedCalls();
    });

    test('没有 announce 的 bencode ⇒ parse', () async {
      wire = _Wire(
          torrentBytes: utf8.encode('d4:info' + 'x' * 80));
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork()
          .downloadTorrentFile('2231376', '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, contains('announce'));
      _expectNoUnexpectedCalls();
    });

    test('连接错误 ⇒ network', () async {
      wire = _Wire(
        throwError: DioException(
          requestOptions: RequestOptions(
              path:
                  'https://ehtracker.org/get/2231376/25198ccc3cd88393897aa5c630eb95d5ec4f695e.torrent'),
          type: DioExceptionType.connectionError,
          message: '连接被重置',
        ),
      );
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final res = await EhTorrentNetwork()
          .downloadTorrentFile('2231376', '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.network);
      _expectNoUnexpectedCalls();
    });

    test('非法 gid / 短 hash ⇒ invalidArgument 且零请求', () async {
      wire = _Wire(torrentBytes: const []);
      EhNetwork().dioFactoryOverride = (options) =>
          Dio(options)..httpClientAdapter = wire;

      final badGid = await EhTorrentNetwork()
          .downloadTorrentFile('12/3', '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
      expect(badGid.errorCode, ResErrorCode.invalidArgument);

      final badHash = await EhTorrentNetwork()
          .downloadTorrentFile('2231376', '25198ccc3cd88393897aa5c630eb95d5ec4f695');
      expect(badHash.errorCode, ResErrorCode.invalidArgument);
      expect(badHash.errorMessage, contains('hash'));

      expect(wire.requests, isEmpty);
      _expectNoUnexpectedCalls();
    });
  });
}
