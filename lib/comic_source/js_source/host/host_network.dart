// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
import 'dart:convert';
import 'dart:io' show HttpHeaders;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:picakeep/foundation/log.dart';

import 'host_cookie.dart';

/// 响应体上限 20MB：超过即失败，避免超大页面把整页文本读进内存打爆宿主。
const int _maxBodyBytes = 20 * 1024 * 1024;

/// 连接 / 接收超时。引擎的 timeout 只覆盖 JS 同步执行，管不到宿主异步调用，
/// 所以网络层必须自带超时，否则请求挂住时 JS 侧会永久等待。
const Duration _connectTimeout = Duration(seconds: 20);
const Duration _receiveTimeout = Duration(seconds: 30);

/// 手动跟随重定向时单次请求最多跳数（与 Dio / dart:io 默认的 5 一致）。
const int _maxRedirects = 5;

/// 会跟随 `Location` 的状态码；300 / 304 / 305 等不在内（与 Dart HttpClient 一致）。
const Set<int> _redirectStatuses = <int>{301, 302, 303, 307, 308};

/// 日志里错误摘要的最大长度：异常 message 可能很长，截断避免一条日志刷屏。
const int _maxErrorSummaryLength = 200;

/// 统计 `<option>` 的响应体上限：只扫 HTML 诊断用，超大页面不扫，避免拖慢请求。
const int _maxOptionScanBytes = 2 * 1024 * 1024;

/// 每个 sourceKey 一个独立 Dio，各自挂独立的 CookieJar（见 host_cookie.dart）。
final Map<String, Dio> _clients = {};

Dio _clientFor(String sourceKey) => _clients.putIfAbsent(sourceKey, () {
      final dio = Dio(
        BaseOptions(
          connectTimeout: _connectTimeout,
          receiveTimeout: _receiveTimeout,
          // ⚠️ 必须 false：重定向由 [_send] 逐跳接管，每跳重新走一遍
          // CookieManager，否则「裸域 → www」那跳会丢 Cookie（见 [_send] 文件头说明）。
          followRedirects: false,
          // 4xx/5xx 不抛异常：状态码交给 JS 源自行判断（fetch 需要读 status）。
          validateStatus: (_) => true,
        ),
      );
      attachCookieJar(dio, sourceKey);
      return dio;
    });

/// 取某个源的 Dio 实例，供 Cookie 与配置使用。
Dio clientFor(String sourceKey) => _clientFor(sourceKey);

/// 释放某个源的 Dio、连接池与 CookieJar；未创建过的 key 静默忽略（卸载可能重复调用）。
void disposeClient(String sourceKey) {
  _clients.remove(sourceKey)?.close(force: true);
  disposeCookieJar(sourceKey);
}

/// 处理 JS 漫画源通过 sendMessage 发来的 HTTP 请求，返回回传给 JS 的结果。
///
/// [sourceKey] 隔离每个源的连接与 Cookie。未知
/// action 抛 [UnsupportedError]，参数非法抛 [ArgumentError]，网络失败统一
/// 转成 [StateError]；任何情况都不静默返回 null。
Future<Object?> hostHttp(
  Map<dynamic, dynamic> message, {
  required String sourceKey,
}) async {
  final action = message['action'];
  if (action is! String) {
    throw ArgumentError.value(action, 'action', 'HTTP 动作名必须是字符串');
  }
  final method = switch (action) {
    'sendRequest' || 'fetch' => _method(message['httpMethod']),
    'fetchBytes' => 'GET',
    _ => action.toUpperCase(),
  };
  return switch (action) {
    // 图片/二进制请求（阅读器取图、封面）：逐请求 INFO 会刷屏，只在失败 / 重定向时记录。
    'fetchBytes' => _bytesResult(
        await _send(sourceKey, message, method, verbose: false)),
    'fetch' ||
    'get' ||
    'post' ||
    'put' ||
    'delete' ||
    'patch' ||
    'sendRequest' =>
      _fetchResult(await _send(sourceKey, message, method)),
    _ => throw UnsupportedError('未实现的 HTTP 动作：$action'),
  };
}

/// 手动跟随重定向时跨域一律丢弃的请求头。
///
/// Cookie 不在这里手动带：下一跳由 `CookieManager.onRequest` 按新 URI 重新从
/// jar 读取（`wnacg` 的父域 `.wnacg.com` 正是靠这一步在 `www` 那一跳重新带上）。
/// 跨域保留源里手写的 Cookie 会泄漏旧凭据，也会和 jar 里的新 Cookie 叠出重复项。
const Set<String> _crossOriginDropHeaders = <String>{
  'cookie',
  'cookie2',
  'authorization',
  'www-authenticate',
  'host',
};

/// 丢弃请求体时一并去掉的实体头（否则转成 GET 还挂着 content-length / content-type）。
const Set<String> _bodyDropHeaders = <String>{
  'content-type',
  'content-length',
  'content-encoding',
  'transfer-encoding',
};

/// 组装并发送一次请求；Dio 异常统一转成 [StateError]，不让实现细节泄漏给 JS。
///
/// 默认用 [ResponseType.bytes]：文本由调用方自行 UTF-8 解码，绕开 Dio 对
/// content-type 的解析（真实站点有 `application/json; charset=utf-8;` 这类
/// 多一个分号的非法头，plain 模式会被 Dio 以 Invalid media type 拒绝）。
///
/// ## 为什么重定向要逐跳自己跟（`followRedirects: false`）
///
/// 2026-12-15 wnacg 真机根因：源 `wnacg.js` 的 `baseUrl` 是裸域
/// `https://wnacg.com`，而站点把它 302 到 `https://www.wnacg.com`；用户登录在
/// `www`，Cookie 已按父域 `.wnacg.com` 写入，第一跳也确实带上了。但若交给
/// `dart:io` 的 HttpClient 跟 302：
/// - Dio 拦截器**不会**对重定向后的请求重跑，`CookieManager.onRequest` 只对初始
///   URI 查一次 jar；
/// - Dart `shouldCopyHeaderOnRedirect` 只对「原 URL 是目标 URL 的子域」放行
///   `cookie`（`www.wnacg.com -> wnacg.com` 才复制），而 `wnacg.com -> www.wnacg.com`
///   会把 `cookie` 头丢掉。
/// 于是 `www` 那一跳反而没 Cookie → 返回登录页（HTTP 200、无 `<option>`）→
/// `loadFolders` 空表 → 网络收藏「暂无收藏夹」。
///
/// 所以这里每一跳都重新调 `client.request`，让 `CookieManager.onRequest/onResponse`
/// 对每个新 URI 重新读/写 jar；重定向语义按 RFC 7231 / 浏览器习惯实现：
/// - 303：非 GET/HEAD 一律转 GET 并丢弃请求体（HEAD 保持 HEAD）；
/// - 301 / 302：仅 POST 转 GET 并丢弃请求体（PUT / DELETE 等保留）；
/// - 307 / 308：保留方法与请求体；
/// - 只跟随 http/https 目标；相对 Location 相对当前请求 URI 解析；
/// - 缺少 / 非法 Location 时把 3xx 原样交给源判断；循环或超过 [_maxRedirects] 跳报错。
///
/// 循环判定与 Dart 的 `followLoops = false` 同口径：同一目标 URL 在本次链里第二次
/// 出现才算循环（`A → B → A` 可走一次，A 这次返回 200 就成功；再要求去 B 才报错）。
///
/// [verbose]：false 时不打「每请求」INFO（`fetchBytes` 取图片/二进制时用，避免
/// 阅读时刷屏）；失败与重定向跳仍会记录。
Future<Response<dynamic>> _send(
  String sourceKey,
  Map<dynamic, dynamic> message,
  String method, {
  ResponseType type = ResponseType.bytes,
  bool verbose = true,
}) async {
  final form = message['form'];
  final data = message['data'] ?? (form == null ? null : _strMap(form));
  final contentType = form != null && message['data'] == null
      ? Headers.formUrlEncodedContentType
      : null;
  final client = _clientFor(sourceKey);
  // 当前这一跳的可变状态；重定向时就地改写。
  var url = _url(message['url']);
  var currentMethod = method;
  Object? currentData = data;
  String? currentContentType = contentType;
  Map<String, String> currentHeaders = _strMap(message['headers']);
  Map<String, String>? currentQuery = _strMap(message['query']);
  var redirects = 0;
  // 已经作为「重定向目标」出现过的 URI：与 Dart HttpClient 的 followLoops=false
  // 同口径——重复命中同一目标才算循环。不把初始 URI 算进来：少数站点会先
  // 「302 到自身并 Set-Cookie」（下一次即成功），一上来就判循环会误伤。
  final redirectTargets = <Uri>{};
  try {
    while (true) {
      final uri = Uri.tryParse(url);
      if (verbose) await _logRequest(sourceKey, currentMethod, url, uri);
      final response = await client.request<dynamic>(
        url,
        data: currentData,
        queryParameters: currentQuery,
        options: Options(
          method: currentMethod,
          headers: currentHeaders,
          contentType: currentContentType,
          responseType: type,
        ),
      );
      final status = response.statusCode ?? 0;
      final location =
          response.headers.value(HttpHeaders.locationHeader)?.trim();
      if (!_redirectStatuses.contains(status) ||
          location == null ||
          location.isEmpty) {
        if (verbose) _logResponse(sourceKey, response, redirects: redirects);
        return response;
      }
      final from = response.requestOptions.uri;
      final next = _resolveRedirect(from, location);
      if (next == null) {
        // Location 非法或不是 http(s)：不猜目标，把 3xx 原样交给源判断。
        Log.warning(
            'JS网络', '$sourceKey $status $from -> 无法跟随的 Location：$location');
        if (verbose) _logResponse(sourceKey, response, redirects: redirects);
        return response;
      }
      if (redirects >= _maxRedirects) {
        Log.warning('JS网络',
            '$sourceKey $currentMethod $url 重定向超过 $_maxRedirects 次，已停止跟随');
        throw StateError('网络请求失败：重定向次数超过 $_maxRedirects 次');
      }
      if (redirectTargets.contains(next)) {
        Log.warning('JS网络', '$sourceKey $currentMethod $url 重定向循环：$next');
        throw StateError('网络请求失败：重定向循环（$next）');
      }
      Log.info('JS网络', '$sourceKey $status $from -> $next');
      // ── 准备下一跳 ──
      // 跨域去掉旧凭据与 host；丢弃请求体时去掉实体头；Cookie 交给下一跳的
      // CookieManager 按新 URI 重新从 jar 读取（每个新 URI 都重跑 onRequest）。
      final crossOrigin = !_sameOrigin(next, from);
      final dropBody = _dropsBodyOnRedirect(currentMethod, status);
      currentHeaders = _redirectHeaders(
        currentHeaders,
        crossOrigin: crossOrigin,
        dropBody: dropBody,
      );
      if (dropBody && currentMethod != 'HEAD') currentMethod = 'GET';
      if (dropBody) {
        currentData = null;
        currentContentType = null;
      }
      // Location 已是完整目标（含它自己的 query）；不再追加首跳的 query / data。
      currentQuery = null;
      redirectTargets.add(next);
      redirects += 1;
      url = next.toString();
    }
  } on DioException catch (error) {
    Log.warning('JS网络',
        '$sourceKey $currentMethod $url 失败：${_dioErrorSummary(error)}');
    throw StateError('网络请求失败：$error');
  }
}

/// 解析重定向 `Location`：相对地址相对当前请求 URI 解析；只接受 http/https。
///
/// 返回 null 表示无法安全跟随（非法 URI、非 http(s) 协议、无 host），调用方把
/// 3xx 响应原样返回，不猜目标。
Uri? _resolveRedirect(Uri from, String location) {
  try {
    final resolved = from.resolve(location).removeFragment();
    if (resolved.scheme != 'http' && resolved.scheme != 'https') return null;
    if (resolved.host.isEmpty) return null;
    return resolved;
  } on FormatException {
    return null;
  }
}

/// 是否同源（协议 + 主机 + 端口；统一小写比较，端口用 Uri 规范化后的默认值）。
bool _sameOrigin(Uri a, Uri b) =>
    a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
    a.host.toLowerCase() == b.host.toLowerCase() &&
    a.port == b.port;

/// 该跳是否应按 RFC 7231 / 浏览器语义丢弃请求体并改用 GET。
///
/// 303：除 GET / HEAD 外一律转 GET；301 / 302：仅 POST 转 GET；307 / 308：保留。
/// HEAD 永远不带 body，也不改方法。
bool _dropsBodyOnRedirect(String method, int status) {
  if (method == 'GET' || method == 'HEAD') return false;
  if (status == 303) return true;
  if (status == 301 || status == 302) return method == 'POST';
  return false;
}

/// 计算下一跳要带的请求头：跨域去掉旧凭据与 host，丢弃 body 时去掉实体头。
Map<String, String> _redirectHeaders(
  Map<String, String> source, {
  required bool crossOrigin,
  required bool dropBody,
}) {
  final out = <String, String>{};
  for (final entry in source.entries) {
    final key = entry.key.toLowerCase();
    if (crossOrigin && _crossOriginDropHeaders.contains(key)) continue;
    if (dropBody && _bodyDropHeaders.contains(key)) continue;
    out[entry.key] = entry.value;
  }
  return out;
}

/// 打一条「请求前」INFO：方法、完整 URL、该 URI 在 jar 里的 Cookie 条数。
///
/// **只打条数，禁止打印 Cookie 值 / Authorization / Set-Cookie**（安全铁律：
/// 日志会被复制、导出、分享给他人排查）。读 jar 失败只记 `cookie=?`，不阻断请求。
Future<void> _logRequest(
  String sourceKey,
  String method,
  String url,
  Uri? uri,
) async {
  var cookies = '';
  if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
    try {
      final count = (await cookieJarFor(sourceKey).loadForRequest(uri)).length;
      cookies = ' cookie=$count';
    } catch (_) {
      cookies = ' cookie=?';
    }
  }
  Log.info('JS网络', '$sourceKey $method $url$cookies');
}

/// 打一条「收到响应」INFO：状态码、最终 URL、字节数、重定向次数、`<option>` 数。
///
/// `<option>` 只对 HTML 响应统计：收藏夹下拉框就是靠它解析的；日志里出现
/// `options=N` 而 `favorite_data` 报 `folders=0` 时，可直接区分「页面没有选项」
/// 与「请求没到收藏页 / 未登录」。只记数量，不记页面内容。
void _logResponse(
  String sourceKey,
  Response<dynamic> response, {
  required int redirects,
}) {
  final status = response.statusCode ?? 0;
  final uri = response.requestOptions.uri;
  final bytes = _responseByteLength(response);
  final options = _countOptions(response);
  final parts = <String>[
    '$sourceKey $status $uri',
    if (bytes != null) 'bytes=$bytes',
    'redirects=$redirects',
    if (options != null) 'options=$options',
  ];
  Log.info('JS网络', parts.join(' '));
}

/// 响应体字节数（bytes 模式是 List<int>；字符串按 UTF-8 估）；未知返回 null。
int? _responseByteLength(Response<dynamic> response) {
  final data = response.data;
  if (data == null) return 0;
  if (data is List<int>) return data.length;
  if (data is String) return utf8.encode(data).length;
  return null;
}

/// HTML 响应里的 `<option` 标签数；非 HTML / 非字节响应 / 超大页面返回 null。
///
/// 用 latin1 解码足够认出 ASCII 标签（不关心中文编码）；只统计数量，不返回内容。
int? _countOptions(Response<dynamic> response) {
  final data = response.data;
  if (data is! List<int> || data.length > _maxOptionScanBytes) return null;
  final path = response.requestOptions.uri.path.toLowerCase();
  final contentType = (response.headers.value(HttpHeaders.contentTypeHeader) ?? '')
      .toLowerCase();
  final html = contentType.contains('html') ||
      path.endsWith('.html') ||
      path.endsWith('.htm') ||
      path.endsWith('/');
  if (!html) return null;
  final text = latin1.decode(data, allowInvalid: true);
  return RegExp(r'<option\b', caseSensitive: false).allMatches(text).length;
}

/// 失败日志摘要：类型 + 状态码 + 截断后的 message。
///
/// **不输出请求头 / 响应正文 / error 原始对象**：避免 Cookie、Authorization 等
/// 凭据随日志泄漏。`validateStatus` 恒真，`badResponse` 正常不会出现。
String _dioErrorSummary(DioException error) {
  var message = (error.message ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (message.length > _maxErrorSummaryLength) {
    message = '${message.substring(0, _maxErrorSummaryLength)}…';
  }
  final status = error.response?.statusCode;
  return <String>[
    'type=${error.type.name}',
    if (status != null) 'status=$status',
    if (message.isNotEmpty) 'message=$message',
  ].join(' ');
}

/// 把响应体当字节取出（bytes 模式下 data 是 List<int>）；超过上限抛 [StateError]。
Uint8List _rawBytes(Response<dynamic> response) {
  final data = response.data;
  if (data is Uint8List) {
    _checkSize(data.length);
    return data;
  }
  if (data is List<int>) {
    _checkSize(data.length);
    return Uint8List.fromList(data);
  }
  // 极少数情况下 Dio 仍返回字符串（如 mock）：按 UTF-8 编回去。
  final text = '${data ?? ''}';
  final bytes = Uint8List.fromList(utf8.encode(text));
  _checkSize(bytes.length);
  return bytes;
}

/// 响应体文本：自行 UTF-8 解码，绕开 Dio 的 media-type 解析（内置源同样用 bytes）。
///
/// allowMalformed: true —— 少数站点编码不干净，不能因为一个坏字节就整页失败。
String _text(Response<dynamic> response) =>
    utf8.decode(_rawBytes(response), allowMalformed: true);

/// 取二进制响应体；超过上限抛 [StateError]。
Uint8List _bytes(Response<dynamic> response) => _rawBytes(response);

/// fetch 的结果结构：状态码 + 响应头 + 响应体文本。
Map<String, Object> _fetchResult(Response<dynamic> response) => {
      'status': response.statusCode ?? 0,
      'headers': <String, String>{
        for (final entry in response.headers.map.entries)
          entry.key: entry.value.join(', '),
      },
      'body': _text(response),
    };

/// fetchBytes 的结果结构：状态码 + 响应头 + 响应体二进制。
Map<String, Object> _bytesResult(Response<dynamic> response) => {
      'status': response.statusCode ?? 0,
      'headers': <String, String>{
        for (final entry in response.headers.map.entries)
          entry.key: entry.value.join(', '),
      },
      'body': _bytes(response),
    };

/// 解析显式 method 参数：缺省按 GET，非法值抛 [ArgumentError]。
String _method(Object? value) {
  if (value == null) return 'GET';
  if (value is String && value.trim().isNotEmpty) {
    return value.trim().toUpperCase();
  }
  throw ArgumentError.value(value, 'method', 'HTTP 方法名必须是非空字符串');
}

/// 读取必填 URL；缺失或空串抛 [ArgumentError]，避免 dio 报难读的内部错误。
String _url(Object? value) {
  if (value is String && value.trim().isNotEmpty) return value.trim();
  throw ArgumentError.value(value, 'url', 'HTTP 请求缺少 url');
}

/// 把 JS 传来的键值对统一转成字符串映射；null 视为空表，非 Map 抛错。
///
/// JS 侧不区分类型（数字、布尔都可能），统一在这里转换，避免 dio 因为类型
/// 不符抛出难读的内部错误。
Map<String, String> _strMap(Object? v) {
  if (v == null) return <String, String>{};
  if (v is! Map) {
    throw ArgumentError.value(v, 'v', '需要键值对，实际是 ${v.runtimeType}');
  }
  return v.map((key, value) => MapEntry('$key', '${value ?? ''}'));
}

/// 统一的大小校验：超过 [_maxBodyBytes] 即失败。
void _checkSize(int length) {
  if (length > _maxBodyBytes) {
    throw StateError('响应体过大：$length 字节，上限 $_maxBodyBytes 字节');
  }
}
