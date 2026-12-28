import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'definition.dart';
import 'package:picakeep/network/cookie_jar.dart';

/// Private transport: no application Dio interceptors, shared credentials or logs.
/// DNS is checked and the validated address is used for the actual connection.
class DeclarativeTransport {
  DeclarativeTransport(this.definition, {this.testOrigin});
  final SourceDefinition definition;

  /// Tests only: exact loopback origin. Never derived from a source definition.
  final Uri? testOrigin;
  CookieJarSql? cookieJar;
  String? authOrigin;
  String? bearer;
  void bindSession(
      {required String cookiePath, String? origin, String? token}) {
    if (origin != null && !definition.origins('auth').contains(origin)) {
      throw const FormatException('已保存账号的登录域不在此版本授权范围，须先清理账号');
    }
    cookieJar ??= CookieJarSql(cookiePath);
    authOrigin = origin;
    bearer = token;
  }

  bool _sendAuthentication(Uri uri, String purpose) =>
      purpose != 'image' &&
      purpose != 'update' &&
      uri.origin == authOrigin &&
      definition.origins('auth').contains(uri.origin);
  void clearSession() {
    cookieJar?.deleteAll();
    bearer = null;
    authOrigin = null;
  }

  final _client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  int _active = 0;
  bool _closed = false;
  final _waiters = <Completer<void>>[];
  void close() {
    _closed = true;
    _client.close(force: true);
    cookieJar?.dispose();
    cookieJar = null;
    for (final waiter in _waiters) {
      if (!waiter.isCompleted) waiter.completeError(StateError('源已停用'));
    }
    _waiters.clear();
  }

  Future<void> _acquire({StreamImageAbortSignal? abortSignal}) async {
    if (_closed) throw StateError('源已停用');
    if (abortSignal?.isAborted == true) throw StateError('已取消');
    if (_active >= 3) {
      final waiter = Completer<void>();
      _waiters.add(waiter);
      if (abortSignal != null) {
        unawaited(abortSignal.aborted.then((_) {
          if (_waiters.remove(waiter)) {
            waiter.completeError(StateError('已取消'));
          }
        }));
      }
      await waiter.future;
    } else {
      _active++;
    }
    // A queued request owns the released slot only once its waiter completes.
    // Cancellation before admission removes the waiter without freeing a slot
    // still held by another request; cancellation at admission gives it back.
    if (_closed || abortSignal?.isAborted == true) {
      _release();
      throw StateError(_closed ? '源已停用' : '已取消');
    }
  }

  void _release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete();
    } else {
      _active--;
    }
  }

  static bool publicAddress(InternetAddress address) {
    if (address.isLoopback || address.isLinkLocal || address.isMulticast) {
      return false;
    }
    final b = address.rawAddress;
    if (address.type == InternetAddressType.IPv4) {
      return !(b[0] == 0 ||
          b[0] == 10 ||
          b[0] == 127 ||
          b[0] >= 224 ||
          (b[0] == 100 && b[1] >= 64 && b[1] <= 127) ||
          (b[0] == 169 && b[1] == 254) ||
          (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
          (b[0] == 192 && (b[1] == 168 || b[1] == 0)) ||
          (b[0] == 198 && (b[1] == 18 || b[1] == 19)));
    }
    if (b.every((x) => x == 0) ||
        (b[0] & 0xfe) == 0xfc ||
        (b.take(10).every((x) => x == 0) && b[10] == 255 && b[11] == 255)) {
      return false;
    }
    return true;
  }

  Uri validate(Uri uri, String purpose) {
    final test = testOrigin != null && uri.origin == testOrigin!.origin;
    if (!test &&
        (uri.scheme != 'https' ||
            !definition.origins(purpose).contains(uri.origin))) {
      throw const FormatException('源请求超出已确认网络域');
    }
    if (uri.userInfo.isNotEmpty || uri.hasFragment || uri.host.isEmpty) {
      throw const FormatException('无效的源请求地址');
    }
    return uri;
  }

  Uri resolve(String raw, Uri base, String purpose) =>
      validate(base.resolve(raw), purpose);

  Future<HttpClientResponse> _open(Uri uri, String purpose,
      {String method = 'GET',
      Map<String, String> headers = const {},
      List<int>? body,
      StreamImageAbortSignal? abortSignal}) async {
    validate(uri, purpose);
    if (_closed) throw StateError('源已停用');
    // Keep URI's hostname for TLS SNI/certificate validation, pin TCP to the
    // addresses checked here, and repeat this check after every redirect.
    _client.findProxy = (_) => 'DIRECT';
    _client.connectionFactory = (target, proxyHost, proxyPort) async {
      if (![
            'api',
            'image',
            'auth',
            'update'
          ].any((role) => definition.origins(role).contains(target.origin)) &&
          !(testOrigin != null && target.origin == testOrigin!.origin)) {
        throw const FormatException('连接域未获授权');
      }
      final addresses = await InternetAddress.lookup(target.host)
          .timeout(const Duration(seconds: 15));
      final allowed = testOrigin != null && target.origin == testOrigin!.origin;
      if (addresses.isEmpty ||
          (!allowed && addresses.any((a) => !publicAddress(a)))) {
        throw const FormatException('源网络域解析到受限制地址');
      }
      return Socket.startConnect(addresses.first, target.port);
    };
    final networkUri = testOrigin == null
        ? uri
        : uri.replace(
            scheme: testOrigin!.scheme,
            host: testOrigin!.host,
            port: testOrigin!.port);
    if (abortSignal?.isAborted == true) throw StateError('已取消');
    final opening = _client
        .openUrl(method, networkUri)
        .timeout(const Duration(seconds: 20));
    var finished = false;
    final cancelled = abortSignal?.aborted.then<HttpClientRequest>((_) {
      if (!finished) {
        unawaited(opening.then((request) => request.abort(StateError('已取消')),
            onError: (Object _) {}));
      }
      throw StateError('已取消');
    });
    final request =
        await (cancelled == null ? opening : Future.any([opening, cancelled]));
    final cancellation = abortSignal?.aborted.then<HttpClientResponse>((_) {
      if (!finished) request.abort(StateError('已取消'));
      throw StateError('已取消');
    });
    request.followRedirects = false;
    for (final header in headers.entries) {
      request.headers.set(header.key, header.value);
    }
    if (_sendAuthentication(uri, purpose)) {
      final cookies = cookieJar?.loadForRequestCookieHeader(uri) ?? '';
      if (cookies.isNotEmpty) {
        request.headers.set(HttpHeaders.cookieHeader, cookies);
      }
      if (bearer?.isNotEmpty == true) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
      }
    }
    if (body != null) request.add(body);
    final closing = request.close().timeout(const Duration(seconds: 20));
    late HttpClientResponse response;
    try {
      response = await (cancellation == null
          ? closing
          : Future.any([closing, cancellation]));
    } catch (error) {
      // A timed-out header request must release its socket as well as the
      // admission slot, so a silent server cannot accumulate orphan requests.
      request.abort(error);
      rethrow;
    } finally {
      finished = true;
    }
    if (_sendAuthentication(uri, purpose)) {
      final cookies = response.cookies.where((cookie) {
        final domain =
            cookie.domain?.replaceFirst(RegExp(r'^\.'), '') ?? uri.host;
        return domain == uri.host || uri.host.endsWith('.$domain');
      }).toList();
      cookieJar?.saveFromResponse(uri, cookies);
    }
    return response;
  }

  Future<HttpClientResponse> _response(Uri uri, String purpose,
      {String method = 'GET',
      Map<String, String> headers = const {},
      List<int>? body,
      StreamImageAbortSignal? abortSignal}) async {
    var target = uri;
    for (var hop = 0; hop <= 4; hop++) {
      final response = await _open(target, purpose,
          method: method,
          headers: headers,
          body: body,
          abortSignal: abortSignal);
      if ([301, 302, 303, 307, 308].contains(response.statusCode)) {
        final location = response.headers.value('location');
        await response.listen((_) {}).cancel();
        if (method != 'GET' || location == null || hop == 4) {
          throw const FormatException('源请求重定向不可用');
        }
        target = validate(target.resolve(location), purpose);
        continue;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.listen((_) {}).cancel();
        throw HttpException('源请求失败（HTTP ${response.statusCode}）');
      }
      return response;
    }
    throw const FormatException('源请求重定向过多');
  }

  Future<String> text(Uri uri,
      {String purpose = 'api',
      String method = 'GET',
      Map<String, String> headers = const {},
      List<int>? body,
      int limit = SourceDefinition.maxTextBytes}) async {
    await _acquire();
    try {
      final response = await _response(uri, purpose,
          method: method, headers: headers, body: body);
      if (response.contentLength > limit) {
        await response.listen((_) {}).cancel();
        throw const FormatException('响应超过宿主上限');
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 20))) {
        if (bytes.length + chunk.length > limit) {
          throw const FormatException('响应超过宿主上限');
        }
        bytes.addAll(chunk);
      }
      return utf8.decode(bytes);
    } finally {
      _release();
    }
  }

  Future<StreamImageLoadResult> image(String raw,
      {StreamImageAbortSignal? abortSignal,
      int maximumBytes = 512 * 1024 * 1024}) async {
    final uri = validate(Uri.parse(raw), 'image');
    await _acquire(abortSignal: abortSignal);
    try {
      if (abortSignal?.isAborted == true) throw StateError('已取消');
      final response = await _response(uri, 'image', abortSignal: abortSignal);
      if (maximumBytes < 1 || maximumBytes > 512 * 1024 * 1024) {
        throw const FormatException('图片限额无效');
      }
      final limit = maximumBytes;
      if (response.contentLength > limit) {
        await response.listen((_) {}).cancel();
        throw const FormatException('图片超过宿主上限');
      }
      final kind = response.headers.contentType?.mimeType ?? '';
      if (!kind.startsWith('image/') && kind != 'application/octet-stream') {
        await response.listen((_) {}).cancel();
        throw const FormatException('源未返回图片');
      }
      var released = false;
      var cancelling = false;
      Future<void>? cancellation;
      StreamSubscription<List<int>>? subscription;
      void release() {
        if (!released) {
          released = true;
          _release();
        }
      }

      final controller = StreamController<List<int>>();
      var count = 0;
      controller.onListen = () {
        if (cancelling || released) return;
        subscription =
            response.timeout(const Duration(seconds: 20)).listen((chunk) {
          count += chunk.length;
          if (count > limit || abortSignal?.isAborted == true) {
            controller.addError(StateError('图片过大或已取消'));
            unawaited(subscription?.cancel());
            unawaited(controller.close());
            release();
          } else {
            controller.add(chunk);
          }
        }, onError: (Object e, StackTrace s) {
          controller.addError(e, s);
          unawaited(controller.close());
          release();
        }, onDone: () {
          unawaited(controller.close());
          release();
        });
      };
      controller.onPause = () => subscription?.pause();
      controller.onResume = () => subscription?.resume();
      controller.onCancel = () async {
        await subscription?.cancel();
        release();
      };
      Future<void> cancel() {
        if (released) return Future.value();
        return cancellation ??= () async {
          cancelling = true;
          // Reader eviction and its abort signal may arrive together. Claim the
          // response once, including when cancellation precedes onListen.
          subscription ??= response.listen((_) {}, onError: (Object _) {});
          try {
            await subscription?.cancel();
          } finally {
            if (!controller.isClosed) {
              if (controller.hasListener) {
                controller.addError(StateError('已取消'));
              }
              unawaited(controller.close());
            }
            release();
          }
        }();
      }

      if (abortSignal != null) {
        unawaited(abortSignal.aborted.then((_) => cancel()));
      }
      return StreamImageLoadResult(
          stream: controller.stream,
          expectedTotalBytes:
              response.contentLength >= 0 ? response.contentLength : null,
          cancel: cancel);
    } catch (_) {
      _release();
      rethrow;
    }
  }
}
