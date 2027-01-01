import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'plaza_preferences.dart';
import 'plaza_store.dart';

bool get plazaAdultEnabled =>
    ComicSourceSettings.fromSettings(appdata.settings).r18SourcesVisible;

class PlazaError implements Exception {
  const PlazaError(this.message, [this.status = 0]);
  final String message;
  final int status;
  @override
  String toString() => message;
}

/// 公开请求无认证、不记录响应；令牌只保存在进程内，切换站点立即失效。
class PlazaApi extends ChangeNotifier {
  PlazaApi._() {
    _endpoint = PlazaPreferences.instance.endpoint;
    PlazaPreferences.instance.addListener(() {
      if (_endpoint == PlazaPreferences.instance.endpoint) return;
      _endpoint = PlazaPreferences.instance.endpoint;
      _siteGeneration++;
      revision++;
      clear();
    });
  }
  static final instance = PlazaApi._();
  late String _endpoint;
  String get endpoint => _endpoint;
  int _siteGeneration = 0;
  int revision = 0;
  String? _session;
  int _expires = 0;
  PlazaJson? _user;
  PlazaJson? get user => signedIn ? _user : null;
  int? remaining;
  bool get signedIn =>
      _session != null && DateTime.now().millisecondsSinceEpoch < _expires;
  void clear() {
    _session = null;
    _user = null;
    remaining = null;
    notifyListeners();
  }

  void login(PlazaJson data, String origin) {
    if (origin != endpoint || origin.isEmpty) {
      throw const PlazaError('服务地址已更改，请重新登录');
    }
    _expires = data['expiresAt'];
    _session = data['sessionToken'];
    _user = data['user'];
    remaining = data['remaining'];
    notifyListeners();
  }

  void changed() {
    revision++;
    PlazaStore.instance.invalidate();
    notifyListeners();
  }

  late final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..userAgent = 'PicaKeep-Plaza/1.0'
    ..findProxy = (uri) {
      if (['localhost', '127.0.0.1', '::1'].contains(uri.host)) return 'DIRECT';
      final proxy = appdata.settings[8].trim();
      return proxy.isNotEmpty && proxy != '0'
          ? 'PROXY $proxy'
          : HttpClient.findProxyFromEnvironment(uri);
    };

  Uri _uri(String path, Map<String, String> query) {
    if (endpoint.isEmpty) throw const PlazaError('请在设置里的广场页面配置服务地址');
    if (query['tier'] == 'r18' && !plazaAdultEnabled) {
      throw const PlazaError('当前只允许全年龄内容');
    }
    final uri = Uri.parse('$endpoint/api/v1$path')
        .replace(queryParameters: query.isEmpty ? null : query);
    if (uri.userInfo.isNotEmpty ||
        (uri.scheme != 'https' &&
            !(uri.scheme == 'http' &&
                ['localhost', '127.0.0.1', '::1'].contains(uri.host)))) {
      throw const PlazaError('请使用安全的广场地址');
    }
    return uri;
  }

  /// 先交付本地副本，再按 TTL 或显式刷新做 ETag 协商；缓存键含站点和档位。
  Future<PlazaJson> public(String path, Map<String, String> query,
      {bool refresh = false, ValueChanged<PlazaJson>? cached}) async {
    await PlazaPreferences.instance.load();
    final key = _uri(path, query).toString();
    final hit = PlazaStore.instance.cached(key);
    if (hit != null) {
      if (!refresh &&
          DateTime.now().millisecondsSinceEpoch - hit['saved'] < 300000) {
        return hit['body'];
      }
      cached?.call(hit['body']);
    }
    return request(path,
        query: query, auth: false, cacheKey: key, hit: hit, refresh: refresh);
  }

  Future<PlazaJson> request(String path,
      {String method = 'GET',
      Map<String, String> query = const {},
      PlazaJson? body,
      bool auth = true,
      String? idempotency,
      bool refresh = false,
      String? cacheKey,
      PlazaJson? hit}) async {
    final uri = _uri(path, query);
    if (auth && !signedIn) throw const PlazaError('请先登录 GitHub', 401);
    final generation = _siteGeneration;
    final cacheRevision = revision;
    final token = _session;
    final req =
        await _http.openUrl(method, uri).timeout(const Duration(seconds: 20));
    if (generation != _siteGeneration || (auth && token != _session)) {
      req.abort();
      throw const PlazaError('服务或账号已更改');
    }
    req.followRedirects = false;
    if (refresh) req.headers.set('Cache-Control', 'no-cache');
    req.headers.set('Accept', 'application/json');
    if (auth) req.headers.set('Authorization', 'Bearer $token');
    if (idempotency != null) req.headers.set('Idempotency-Key', idempotency);
    if (hit?['etag'] != null) req.headers.set('If-None-Match', hit!['etag']);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
    }
    final res = await req.close().timeout(const Duration(seconds: 30));
    final text = await utf8.decoder
        .bind(res)
        .join()
        .timeout(const Duration(seconds: 30));
    if (generation != _siteGeneration || (auth && token != _session)) {
      throw const PlazaError('服务或账号已更改');
    }
    if (cacheKey != null && cacheRevision != revision) {
      throw const PlazaError('清单已更新，请刷新');
    }
    if (res.statusCode == 304 && hit != null && cacheKey != null) {
      PlazaStore.instance.cache(cacheKey, hit['etag'], hit['body']);
      return hit['body'];
    }
    // 收到明确的下架/删除信号后，不能把旧详情当成离线内容继续展示。
    if (res.statusCode == 404 &&
        method == 'GET' &&
        (path.startsWith('/lists/') || path.startsWith('/me/lists/'))) {
      changed();
    }
    if (res.statusCode == 401 && auth) clear();
    PlazaJson result;
    try {
      result =
          text.isEmpty ? <String, dynamic>{} : jsonDecode(text) as PlazaJson;
    } catch (_) {
      if (res.statusCode == 412) {
        throw const PlazaError('版本冲突，请刷新线上清单后再编辑', 412);
      }
      throw PlazaError('服务响应异常（${res.statusCode}）', res.statusCode);
    }
    final errorObj = result['error'] is Map ? result['error'] as Map : null;
    final errorCode = errorObj?['code'] as String?;
    final errorMessage = errorObj?['message'] as String?;
    if (res.statusCode == 412 || errorCode == 'version') {
      throw PlazaError(
          errorMessage ?? '版本冲突，请刷新线上清单后再编辑', res.statusCode);
    }
    if (res.statusCode == 429) {
      var message = errorMessage ?? '今日额度已用完或不足';
      final resetAt = errorObj?['resetAt'];
      if (resetAt is int) {
        final local = DateTime.fromMillisecondsSinceEpoch(resetAt)
            .toLocal()
            .toString()
            .substring(0, 16);
        message = '$message（$local 重置）';
      }
      throw PlazaError(message, 429);
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw PlazaError(
          errorMessage ?? '服务请求失败（${res.statusCode}）', res.statusCode);
    }
    if (!auth && method == 'GET' && cacheKey != null) {
      PlazaStore.instance.cache(cacheKey, res.headers.value('etag'), result);
    }
    if (auth && result['remaining'] is int) remaining = result['remaining'];
    return result;
  }
}

String plazaFailure(Object error) {
  if (error is PlazaError) return error.message;
  if (error is FormatException) return error.message;
  return '请求失败，请检查网络或广场地址后重试';
}

String plazaPath(dynamic id) => Uri.encodeComponent(id as String);
