import 'dart:convert';
import 'dart:async';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/network/res.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/painting.dart';
import 'package:uuid/uuid.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'definition.dart';
import 'transport.dart';

class DeclarativeDetail extends CustomComic {
  DeclarativeDetail(
      {required String title,
      required String subTitle,
      required String cover,
      required String id,
      required List<String> tags,
      required String description,
      required String sourceKey,
      required this.chapters})
      : super(title, subTitle, cover, id, tags, description, sourceKey);
  final Map<String, String> chapters;
  @override
  Map<String, dynamic> toJson() => {
        'kind': 'declarative',
        'title': title,
        'subTitle': subTitle,
        'cover': cover,
        'id': id,
        'tags': tags,
        'description': description,
        'chapters': chapters,
        'sourceKey': sourceKey
      };
  factory DeclarativeDetail.fromJson(Map<String, dynamic> json) =>
      DeclarativeDetail(
          title: json['title'] as String,
          subTitle: json['subTitle'] as String,
          cover: json['cover'] as String,
          id: json['id'] as String,
          tags: List<String>.from(json['tags'] as List),
          description: json['description'] as String,
          sourceKey: json['sourceKey'] as String,
          chapters: Map<String, String>.from(json['chapters'] as Map));
}

class DeclarativePage {
  const DeclarativePage(this.items, {this.totalPages, this.hasNext = false});
  final List<CustomComic> items;
  final int? totalPages;
  final bool hasNext;
}

String declarativeDownloadId(String installationId, String comicId) =>
    'declarative_${sha256.convert(utf8.encode('$installationId:$comicId'))}';

class DeclarativeCommentPage {
  const DeclarativeCommentPage(this.items,
      {required this.hasNext, this.totalPages});
  final List<Map<String, Object?>> items;
  final bool hasNext;
  final int? totalPages;
}

class DeclarativeRuntime {
  DeclarativeRuntime(this.definition, this.installationId,
      {DeclarativeTransport? transport})
      : transport = transport ?? DeclarativeTransport(definition);
  final SourceDefinition definition;
  final String installationId;
  final DeclarativeTransport transport;
  Future<void> _accountTail = Future.value();
  Future<T> _accountOperation<T>(Future<T> Function() action) {
    final task = _accountTail.then((_) => action());
    _accountTail =
        task.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return task;
  }

  Map<String, dynamic>? accountData;
  Future<void> Function()? saveAccountData;
  ComicSource? _boundSource;
  ComicSource? get boundSource => _boundSource;
  void bindAccount(ComicSource source) {
    _boundSource = source;
    accountData = source.data;
    saveAccountData = source.saveData;
    final spec = definition.json['account'] as Map?;
    if (spec == null) return;
    transport.bindSession(
        cookiePath: '${source.filePath}.cookies.db',
        origin: source.data['authOrigin'] as String?,
        token:
            spec['mode'] == 'bearer' ? source.data['token'] as String? : null);
  }

  final _providers = <String, ImageProvider>{};
  String get scope {
    final source = _boundSource ?? ComicSource.find(definition.key);
    final token = accountData?['token']?.toString() ?? '';
    final identity = sha256
        .convert(utf8.encode(
            '${transport.authOrigin ?? accountData?['authOrigin'] ?? ''}:$token:${accountData?['sessionIdentity'] ?? ''}'))
        .toString();
    return '$installationId:${definition.revision}:$identity:${source?.onlineGeneration ?? 0}';
  }

  String downloadId(String id) => declarativeDownloadId(installationId, id);
  Future<MappedResponse> request(
      String endpoint, Map<String, String> slots) async {
    return requestSpec(definition.endpoint(endpoint), slots);
  }

  Future<MappedResponse> requestSpec(
      Map<String, dynamic>? spec, Map<String, String> slots,
      {String purpose = 'api'}) async {
    if (spec == null) throw StateError('此源未声明此能力');
    final source = _boundSource ?? ComicSource.find(definition.key);
    if (_boundSource != null &&
        !identical(source, ComicSource.find(definition.key))) {
      throw StateError('漫画源已替换或移除');
    }
    if (source != null && !source.isEnabled) throw StateError('漫画源已停用');
    final generation = source?.onlineGeneration;
    if (accountData?['token'] != null) {
      transport.authOrigin ??= accountData?['authOrigin'] as String?;
      if ((definition.json['account'] as Map?)?['mode'] == 'bearer') {
        transport.bearer ??= accountData?['token'] as String?;
      }
    }
    final req = spec['request'] as Map;
    String substitute(String template, {bool path = false}) =>
        template.replaceAllMapped(RegExp(r'\{([^{}]+)\}'), (m) {
          final value = slots[m[1]];
          if (value == null) throw const FormatException('源请求缺少参数');
          return path ? Uri.encodeComponent(value) : value;
        });
    final base = Uri.parse(req['url'] as String);
    // URI path is already percent encoded. replace(path:) would encode it twice.
    final uri = Uri.parse(
            '${base.origin}${substitute(Uri.decodeComponent(base.path), path: true)}')
        .replace(queryParameters: {
      for (final entry in (req['query'] as Map? ?? {}).entries)
        entry.key as String: substitute(entry.value as String)
    });
    final headers = <String, String>{
      for (final entry in (req['headers'] as Map? ?? {}).entries)
        entry.key as String: substitute(entry.value as String)
    };
    List<int>? body;
    if (req['body'] != null) {
      final values = {
        for (final entry in (req['body'] as Map).entries)
          entry.key as String: substitute(entry.value as String)
      };
      final form = req['bodyType'] == 'form';
      headers['Content-Type'] =
          form ? 'application/x-www-form-urlencoded' : 'application/json';
      body = utf8.encode(
          form ? Uri(queryParameters: values).query : jsonEncode(values));
    }
    final text = await transport.text(uri,
        purpose: purpose,
        method: req['method'] as String? ?? 'GET',
        headers: headers,
        body: body);
    if (source != null &&
        (!identical(source, ComicSource.find(definition.key)) ||
            source.onlineGeneration != generation)) {
      throw StateError('账号或源状态已变化');
    }
    return MappedResponse(spec, text);
  }

  Map<String, dynamic>? _cap(String group, String action) {
    final value = (definition.json[group] as Map?)?[action];
    return value is Map ? Map<String, dynamic>.from(value) : null;
  }

  Future<Map<String, Object?>> _write(
      Map<String, dynamic>? spec, Map<String, String> slots,
      {String purpose = 'api'}) async {
    ComicSource.requireOnline(definition.key);
    if (purpose != 'auth' && accountData?['token'] == null) {
      throw StateError('需登录后操作');
    }
    final source = ComicSource.find(definition.key);
    final generation = source?.onlineGeneration;
    final response = await requestSpec(spec, slots, purpose: purpose);
    if (!identical(source, ComicSource.find(definition.key)) ||
        ComicSource.find(definition.key)?.onlineGeneration != generation) {
      throw StateError('账号或源状态已变化');
    }
    final fields = response.fields(response.root);
    if (fields['success'] != spec!['success']) {
      throw const FormatException('服务端未确认操作成功');
    }
    return fields;
  }

  Future<String> _csrf(Map<String, String> slots) async {
    final spec = _cap('account', 'csrf');
    if (spec == null) return '';
    final response = await requestSpec(spec, slots, purpose: 'auth');
    final token = response.fields(response.root)['csrf']?.toString() ?? '';
    if (token.isEmpty) throw const FormatException('登录CSRF字段缺失');
    return token;
  }

  Future<Res<bool>> login(String username, String password) =>
      _accountOperation(() => _login(username, password));
  Future<Res<bool>> _login(String username, String password) async {
    final spec = definition.json['account'] as Map?;
    if (spec == null || accountData == null) return const Res.error('此源无账号能力');
    final before = Map<String, dynamic>.from(accountData!);
    final cookies = transport.cookieJar!.snapshotAll();
    final previousOrigin = transport.authOrigin;
    final previousBearer = transport.bearer;
    try {
      final loginSpec = _cap('account', 'login')!;
      final origin =
          Uri.parse((loginSpec['request'] as Map)['url'] as String).origin;
      transport.authOrigin = origin;
      final csrf = await _csrf({'username': username, 'password': password});
      final fields = await _write(
          loginSpec, {'username': username, 'password': password, 'csrf': csrf},
          purpose: 'auth');
      final token = spec['mode'] == 'bearer'
          ? fields['token']?.toString() ?? ''
          : 'cookie_session';
      if (token.isEmpty ||
          (spec['mode'] == 'cookie' &&
              transport.cookieJar!.loadForRequest(Uri.parse(origin)).isEmpty)) {
        throw const FormatException('登录未取得有效认证会话');
      }
      accountData!['token'] = token;
      accountData!['authOrigin'] = origin;
      accountData!['name'] = fields['name']?.toString() ?? username;
      accountData!['sessionIdentity'] = const Uuid().v4();
      await saveAccountData!();
      transport.bearer = spec['mode'] == 'bearer' ? token : null;
      ComicSource.notifyAvailabilityChanged(definition.key);
      return const Res(true);
    } catch (_) {
      accountData!
        ..clear()
        ..addAll(before);
      try {
        await saveAccountData!();
      } catch (_) {}
      transport.cookieJar!.restoreSnapshot(cookies);
      transport.authOrigin = previousOrigin;
      transport.bearer = previousBearer;
      return const Res.error('登录失败，原账号与Cookie已保留');
    }
  }

  Future<void> logout() => _accountOperation(_logout);

  /// Clear only this installation's local account, without contacting the site.
  /// Disabled sources can use this path; preferences and saved books are kept.
  Future<void> forgetCredentials() => _accountOperation(() async {
        final data = accountData;
        final save = saveAccountData;
        if (data == null || save == null) {
          throw StateError('源账号数据尚未加载');
        }
        final before = Map<String, dynamic>.from(data);
        final cookies = transport.cookieJar?.snapshotAll();
        final origin = transport.authOrigin;
        final bearer = transport.bearer;
        try {
          data
            ..remove('token')
            ..remove('authOrigin')
            ..remove('sessionIdentity')
            ..remove('name');
          await save();
          transport.clearSession();
          _providers.clear();
          ComicSource.notifyAvailabilityChanged(definition.key);
        } catch (_) {
          data
            ..clear()
            ..addAll(before);
          if (cookies != null) transport.cookieJar?.restoreSnapshot(cookies);
          transport.authOrigin = origin;
          transport.bearer = bearer;
          try {
            await save();
          } catch (_) {}
          rethrow;
        }
      });
  Future<void> _logout() async {
    final data = accountData!;
    final old = Map<String, dynamic>.from(data);
    final cookies = transport.cookieJar!.snapshotAll();
    final origin = transport.authOrigin;
    final bearer = transport.bearer;
    try {
      if (_cap('account', 'logout') != null) {
        await _write(_cap('account', 'logout'), {}, purpose: 'auth');
      }
      data
        ..remove('token')
        ..remove('authOrigin')
        ..remove('sessionIdentity')
        ..remove('name');
      await saveAccountData!();
      transport.clearSession();
      ComicSource.notifyAvailabilityChanged(definition.key);
    } catch (_) {
      data
        ..clear()
        ..addAll(old);
      try {
        await saveAccountData!();
      } catch (_) {}
      transport.cookieJar!.restoreSnapshot(cookies);
      transport.authOrigin = origin;
      transport.bearer = bearer;
      rethrow;
    }
  }

  Future<DeclarativePage> favorites(int page) async {
    if (accountData?['token'] == null) throw StateError('需要登录');
    _validatePage(page);
    return _mappedPage(_cap('favorites', 'list')!, {'page': '$page'});
  }

  Future<Res<bool>> writeFavorite(String id, bool adding) =>
      _accountOperation(() => _writeFavorite(id, adding));
  Future<Res<bool>> _writeFavorite(String id, bool adding) async {
    try {
      await _write(_cap('favorites', adding ? 'add' : 'remove'),
          {'comicId': id, 'csrf': await _csrf({})});
      return const Res(true);
    } catch (_) {
      return const Res.error('远端收藏结果未能确认，请重试');
    }
  }

  Future<DeclarativeCommentPage> comments(String id, int page) async {
    _validatePage(page);
    final spec = _cap('comments', 'list')!;
    final response = await requestSpec(spec, {'comicId': id, 'page': '$page'});
    final paging = _pagination(response, page);
    return DeclarativeCommentPage(
        response.items().map(response.fields).toList(),
        hasNext: paging.hasNext,
        totalPages: paging.totalPages);
  }

  Future<Res<bool>> sendComment(String id, String content) =>
      _accountOperation(() => _sendComment(id, content));
  Future<Res<bool>> _sendComment(String id, String content) async {
    if (content.trim().isEmpty || content.length > 2000) {
      return const Res.error('评论须为1至2000字');
    }
    try {
      await _write(_cap('comments', 'send'),
          {'comicId': id, 'content': content, 'csrf': await _csrf({})});
      return const Res(true);
    } catch (_) {
      return const Res.error('评论发送结果未确认，不会自动重发');
    }
  }

  Future<DeclarativePage> _mappedPage(
      Map<String, dynamic> spec, Map<String, String> slots) async {
    ComicSource.requireOnline(definition.key);
    final response = await requestSpec(spec, slots);
    final base = Uri.parse((spec['request'] as Map)['url'] as String);
    final items = response
        .items()
        .map((node) => _comic(response.fields(node), base))
        .toList();
    final paging = _pagination(response, int.parse(slots['page'] ?? '1'));
    return DeclarativePage(items,
        totalPages: paging.totalPages, hasNext: paging.hasNext);
  }

  ({int? totalPages, bool hasNext}) _pagination(
      MappedResponse response, int page) {
    _validatePage(page);
    final paging =
        response.endpoint['pagination'] as Map? ?? const {'mode': 'none'};
    if (paging['mode'] != 'page') return (totalPages: null, hasNext: false);
    int? total;
    if (paging['totalPages'] != null) {
      final raw = response.read(response.root, paging['totalPages']);
      total = int.tryParse(raw?.toString() ?? '');
      if (total == null || total < 1 || total > 100000) {
        throw const FormatException('总页数无效');
      }
    }
    bool hasNext;
    if (paging['next'] != null) {
      final value = response.read(response.root, paging['next']);
      if (value == null ||
          (value is! bool && value is! num && value is! String)) {
        throw const FormatException('响应缺少有效续页判定');
      }
      hasNext = value == true ||
          value == 1 ||
          (value is String &&
              value.isNotEmpty &&
              value != 'false' &&
              value != '0');
    } else {
      hasNext = total != null && page < total;
    }
    return (totalPages: total, hasNext: hasNext && page < 100000);
  }

  void _validatePage(int page) {
    if (page < 1 || page > 100000) throw const FormatException('页码超过宿主上限');
  }

  String _required(Map<String, Object?> fields, String name) {
    final value = fields[name]?.toString() ?? '';
    if (value.trim().isEmpty) throw FormatException('源响应缺少 $name');
    return value;
  }

  List<String> _strings(Object? value) => value == null
      ? []
      : value is List
          ? value.map((v) => v.toString()).toList()
          : [value.toString()];
  CustomComic _comic(Map<String, Object?> fields, Uri base) => CustomComic(
      _required(fields, 'title'),
      fields['subTitle']?.toString() ?? '',
      transport.resolve(_required(fields, 'cover'), base, 'image').toString(),
      _required(fields, 'id'),
      _strings(fields['tags']),
      fields['description']?.toString() ?? '',
      definition.key);
  Future<DeclarativePage> page(String role,
      {String keyword = '',
      int page = 1,
      String option = '',
      String entryId = ''}) async {
    _validatePage(page);
    final response = await request(role, {
      'keyword': keyword,
      'page': '$page',
      'option': option,
      'entryId': entryId
    });
    final base =
        Uri.parse((response.endpoint['request'] as Map)['url'] as String);
    final items = response
        .items()
        .map((node) => _comic(response.fields(node), base))
        .toList();
    final paging = _pagination(response, page);
    return DeclarativePage(items,
        totalPages: paging.totalPages, hasNext: paging.hasNext);
  }

  Future<DeclarativeDetail> detail(String id) async {
    final response = await request('detail', {'comicId': id});
    final fields = response.fields(response.root);
    final comic = _comic(fields,
        Uri.parse((response.endpoint['request'] as Map)['url'] as String));
    if (comic.id != id) throw const FormatException('详情返回的稳定 ID 不一致');
    final chapters = <String, String>{};
    var raw = fields['chapters'];
    if (raw == null && fields['chapterIds'] is List) {
      final ids = fields['chapterIds'] as List;
      final titles = fields['chapterTitles'] as List?;
      if (titles == null || titles.length != ids.length) {
        throw const FormatException('HTML 章节 ID/名称数量不一致');
      }
      raw = [
        for (var i = 0; i < ids.length; i++) {'id': ids[i], 'title': titles[i]}
      ];
    }
    if (raw is List) {
      for (final chapter in raw) {
        if (chapter is! Map ||
            chapter['id'] == null ||
            chapter['title'] == null) {
          throw const FormatException('章节须有稳定 id/title');
        }
        final key = chapter['id'].toString();
        if (key.isEmpty || chapters.containsKey(key)) {
          throw const FormatException('章节 ID 为空或重复');
        }
        chapters[key] = chapter['title'].toString();
      }
    } else if (raw != null) {
      throw const FormatException('章节映射须为列表');
    }
    if (chapters.isEmpty) chapters[id] = 'EP 1';
    return DeclarativeDetail(
        title: comic.title,
        subTitle: comic.subTitle,
        cover: comic.cover,
        id: comic.id,
        tags: comic.tags,
        description: comic.description,
        sourceKey: definition.key,
        chapters: chapters);
  }

  Future<List<String>> images(String comicId, String chapterId) async {
    final response =
        await request('images', {'comicId': comicId, 'chapterId': chapterId});
    final base =
        Uri.parse((response.endpoint['request'] as Map)['url'] as String);
    final urls = response
        .items()
        .map((node) => transport
            .resolve(_required(response.fields(node), 'url'), base, 'image')
            .toString())
        .toList();
    if (urls.isEmpty) throw const FormatException('章节未取得图片');
    return urls;
  }

  Future<ComicPreviewDocument> previews(
      String comicId, String chapterId) async {
    final response =
        await request('preview', {'comicId': comicId, 'chapterId': chapterId});
    final base =
        Uri.parse((response.endpoint['request'] as Map)['url'] as String);
    final entries = <ComicPreviewEntry>[];
    for (final node in response.items()) {
      final fields = response.fields(node);
      final page = int.tryParse(_required(fields, 'page'));
      if (page == null || page < 1) throw const FormatException('预览页号须为正整数');
      final thumbnail =
          transport.resolve(_required(fields, 'thumbnail'), base, 'image');
      // Stable target is a host-owned identifier, never an original-image URL.
      entries.add(ComicPreviewEntry(
          pageNumber: page,
          target: Uri(
              scheme: 'preview',
              host: definition.key,
              pathSegments: [comicId, chapterId, '$page']),
          thumbnail: thumbnail));
    }
    return ComicPreviewDocument(entries);
  }

  ImageProvider imageProvider(String url) {
    transport.validate(Uri.parse(url), 'image');
    if (_providers.length >= 64) _providers.remove(_providers.keys.first);
    final accessScope = scope;
    return _providers.putIfAbsent(
        '$accessScope:$url',
        () => StreamImageProvider.withProgress(
            () => loadImage(url, expectedScope: accessScope),
            'declarative:$accessScope:$url'));
  }

  /// 作品封面采用统一缓存；阅读正文继续使用原来的流式入口。
  ImageProvider coverProvider(String url, String comicId,
      {CoverOwnerKind? requestCategory}) {
    transport.validate(Uri.parse(url), 'image');
    final accessScope = scope;
    final source = _boundSource ?? ComicSource.find(definition.key);
    bool current() =>
        scope == accessScope &&
        (source == null || source.isEnabled) &&
        (_boundSource == null ||
            identical(source, ComicSource.find(definition.key)));
    final identity = CoverIdentity.fromSource(definition.key, comicId,
        installationId: installationId)!;
    return StreamImageProvider.withProgress(() {
      transport.validate(Uri.parse(url), 'image');
      return CoverCache.instance.loadValidatedSource(identity, url,
          scope: accessScope,
          requestCategory: requestCategory,
          isCurrent: current,
          load: () => loadImage(url, expectedScope: accessScope,
              maximumBytes: CoverCache.maximumNetworkBytes));
    }, 'declarative-cover:$accessScope:$url:${requestCategory?.name}:${CoverCache.instance.viewRevision}');
  }

  Future<StreamImageLoadResult> loadImage(String url,
      {StreamImageAbortSignal? abortSignal,
      int maximumBytes = 512 * 1024 * 1024,
      String? expectedScope}) async {
    final source = _boundSource ?? ComicSource.find(definition.key);
    final accessScope = expectedScope ?? scope;
    bool current() =>
        scope == accessScope &&
        (source == null || source.isEnabled) &&
        (_boundSource == null ||
            identical(source, ComicSource.find(definition.key)));
    if (!current()) throw StateError('漫画源或账号状态已变化');
    final result = await transport.image(url,
        abortSignal: abortSignal, maximumBytes: maximumBytes);
    if (!current()) {
      await result.cancel?.call();
      throw StateError('漫画源或账号状态已变化');
    }
    return StreamImageLoadResult(
        stream: result.stream.map((chunk) {
          if (!current()) {
            unawaited(result.cancel?.call());
            throw StateError('漫画源或账号状态已变化');
          }
          return chunk;
        }),
        expectedTotalBytes: result.expectedTotalBytes,
        cancel: result.cancel);
  }
}
