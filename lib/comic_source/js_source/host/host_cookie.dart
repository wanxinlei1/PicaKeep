// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// Cookie 通道。必须与 http 分开：两者都用 message['action']，
// 若共用 hostHttp，cookie 的 'get'/'delete' 会被当成 HTTP 动词，
// 发出计划外的 GET/DELETE 请求（实测确认）。

import 'dart:io';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:dio/dio.dart';
import 'package:dio_cookie_manager/dio_cookie_manager.dart';
import 'package:picakeep/foundation/log.dart';

/// 每个源一个独立 CookieJar，互不串味。
final Map<String, CookieJar> _jars = {};

/// cookie 落盘根目录（`JsSources.rootDir`）；未设置时退回内存 jar。
Directory? _storageRoot;

/// 指定 cookie 落盘根目录；`JsSources.load()` 拿到数据目录后立即调用。
/// 顺带清空已建 jar：重新 load 后旧 jar 仍指向旧路径，会往废弃目录写 cookie。
void configureCookieStorage(Directory rootDir) {
  _storageRoot = rootDir;
  _jars.clear();
}

/// 取某源的 jar（不存在则创建）。
///
/// **必须持久化**：内存 jar 重启即清空，用户登录一次、下次打开又变未登录。
///
/// `FileStorage` 是**目录**语义而非单文件：cookie_jar 4.0.9 会在该目录下再建
/// `ie0_ps1/`，按 host 每个文件存一份 JSON。所以每源独占一个子目录，否则不同源
/// 的同名 host 会互相覆盖。目录由 jar 首次读写时自行创建 —— `PersistCookieJar`
/// 的初始化是惰性的（每个公开方法内部 await `_checkInitialized`），构造函数同步，
/// 因此这里不需要 async，也不必预先建目录。
///
/// 目录名必须走 [Uri.encodeComponent] 并加 `k_` 前缀：sourceKey 来自不可信 JS，
/// 直接拼路径会被 `../` 穿越出去（同 `store.dart` 的 `_encodeKey` 约束）。
/// 前缀是必需的——`Uri.encodeComponent` 不转义 `.`，光靠它挡不住 key = `..`。
CookieJar cookieJarFor(String sourceKey) => _jars.putIfAbsent(sourceKey, () {
      final root = _storageRoot;
      if (root == null) return CookieJar();
      return PersistCookieJar(
        ignoreExpires: false,
        storage: FileStorage('${root.path}${Platform.pathSeparator}'
            'cookies${Platform.pathSeparator}k_${Uri.encodeComponent(sourceKey)}'),
      );
    });

/// 把 jar 挂到某源的 Dio 上；host_network 建 Dio 时调用。
void attachCookieJar(Dio dio, String sourceKey) {
  // 防重复挂（同一个 Dio 可能被多个入口调用）。
  if (dio.interceptors.any((i) => i is CookieManager)) return;
  dio.interceptors.add(CookieManager(cookieJarFor(sourceKey)));
}

/// 释放某源的 jar（只丢引用，不动磁盘文件 —— 卸载源后重装应保留登录态）。
/// `PersistCookieJar` 没有 `dispose()`：它不开常驻句柄，每次读写开关文件。
void disposeCookieJar(String sourceKey) => _jars.remove(sourceKey);

/// 处理 cookie 类消息；异步返回，JS 侧拿到 Promise。
Future<Object?> hostCookie(
  Map<dynamic, dynamic> message, {
  required String sourceKey,
}) async {
  final action = message['action'];
  final url = message['url'];
  if (url is! String || url.isEmpty) {
    throw ArgumentError('cookie 操作缺少 url');
  }
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    throw ArgumentError('cookie 操作的 url 非法：$url');
  }
  final jar = cookieJarFor(sourceKey);

  try {
    switch (action) {
      case 'set':
        final raw = message['cookies'];
        if (raw is! List) throw ArgumentError('setCookies 的 cookies 必须是数组');
        final list = <Cookie>[];
        for (final item in raw) {
          if (item is! Map) continue;
          final name = '${item['name'] ?? ''}';
          final value = '${item['value'] ?? ''}';
          if (name.isEmpty) continue;
          final cookie = Cookie(name, value);
          final domain = item['domain'];
          if (domain is String && domain.isNotEmpty) cookie.domain = domain;
          list.add(cookie);
        }
        await jar.saveFromResponse(uri, list);
        return null;

      case 'get':
        final list = await jar.loadForRequest(uri);
        return <Map<String, String>>[
          for (final c in list)
            {'name': c.name, 'value': c.value, 'domain': c.domain ?? ''},
        ];

      case 'delete':
        // true 一并清掉 domain 共享 cookie：set 时带 domain 的若只删 host 会残留。
        await jar.delete(uri, true);
        return null;

      default:
        throw UnsupportedError('未实现的 cookie 动作：$action');
    }
  } catch (error) {
    Log.warning('JS源', '$sourceKey cookie $action 失败（$url）：$error');
    rethrow;
  }
}
