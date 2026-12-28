import 'dart:convert';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;

/// Data only. No expression evaluator, executable transforms or remote includes.
class SourceDefinition {
  SourceDefinition._(this.json);
  final Map<String, dynamic> json;
  static const maxDefinitionBytes = 256 * 1024;
  static const maxTextBytes = 4 * 1024 * 1024;
  static const maxListItems = 500;
  static const maxNodes = 50000;
  static const maxDepth = 32;
  String get key => json['sourceKey'] as String;
  String get name => json['name'] as String;
  String get revision => json['revision'] as String;
  String get description => json['description'] as String? ?? '';
  String? get updateUrl => json['updateUrl'] as String?;
  List<String> origins(String purpose) =>
      List<String>.from((json['origins'] as Map)[purpose] ?? const []);
  Map<String, dynamic>? endpoint(String name) =>
      json[name] == null ? null : Map<String, dynamic>.from(json[name] as Map);

  static SourceDefinition parse(String text) {
    if (utf8.encode(text).length > maxDefinitionBytes) {
      throw const FormatException('源配置超过 256 KiB');
    }
    final value = jsonDecode(text);
    checkTree(value);
    if (value is! Map<String, dynamic>) {
      throw const FormatException('配置须为 JSON 对象');
    }
    const fields = {
      'schemaVersion',
      'sourceKey',
      'name',
      'revision',
      'description',
      'origins',
      'updateUrl',
      'search',
      'browse',
      'detail',
      'images',
      'account',
      'favorites',
      'comments',
      'preview'
    };
    if (value.keys.any((key) => !fields.contains(key))) {
      throw const FormatException('不支持的源配置字段');
    }
    if (value['schemaVersion'] != 1) throw const FormatException('不支持的声明式协议版本');
    final key = value['sourceKey'];
    if (key is! String ||
        !RegExp(r'^custom_[a-z][a-z0-9_]{0,47}$').hasMatch(key)) {
      throw const FormatException('sourceKey 须为 custom_ 开头的稳定小写标识');
    }
    for (final field in ['name', 'revision']) {
      if (value[field] is! String ||
          (value[field] as String).trim().isEmpty ||
          (value[field] as String).length > 120) {
        throw FormatException('$field 无效');
      }
    }
    final origins = value['origins'];
    if (origins is! Map ||
        origins.keys
            .any((k) => !{'api', 'image', 'auth', 'update'}.contains(k))) {
      throw const FormatException('需声明 api/image/auth/update 网络域');
    }
    for (final purpose in ['api', 'image', 'auth', 'update']) {
      final list = origins[purpose] ?? [];
      if (list is! List || list.length > 16) {
        throw const FormatException('网络域列表无效');
      }
      for (final origin in list) {
        final uri = Uri.tryParse(origin.toString());
        if (uri == null ||
            uri.scheme != 'https' ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty ||
            uri.hasQuery ||
            uri.hasFragment ||
            (uri.path.isNotEmpty && uri.path != '/')) {
          throw const FormatException('网络域须为 HTTPS origin');
        }
      }
    }
    if ((origins['api'] as List? ?? []).isEmpty ||
        (origins['image'] as List? ?? []).isEmpty) {
      throw const FormatException('api 和 image 域不可为空');
    }
    if (value['search'] == null && value['browse'] == null) {
      throw const FormatException('至少需要搜索或浏览');
    }
    if (value['detail'] == null || value['images'] == null) {
      throw const FormatException('需要详情和章节图片能力');
    }
    for (final entry in ['search', 'browse', 'detail', 'images', 'preview']) {
      if (value[entry] != null) {
        _validateEndpoint(
            Map<String, dynamic>.from(value[entry] as Map), entry);
      }
    }
    final account = value['account'];
    if (account != null) {
      if (account is! Map ||
          account.keys.any((k) => !{
                'mode',
                'login',
                'csrf',
                'logout',
                'requiresLogin'
              }.contains(k)) ||
          !{'cookie', 'bearer'}.contains(account['mode']) ||
          account['login'] is! Map) {
        throw const FormatException('账号仅支持有限 Cookie/Bearer 登录步骤');
      }
      for (final role in ['login', 'csrf', 'logout']) {
        if (account[role] != null) {
          _validateEndpoint(
              Map<String, dynamic>.from(account[role] as Map), role);
        }
      }
      if (account['mode'] == 'bearer' &&
          !(account['login'] as Map)['fields'].containsKey('token')) {
        throw const FormatException('Bearer登录缺少token映射');
      }
      if ((account['login'] as Map)['request']['method'] != 'POST' ||
          ((account['csrf'] as Map?)?['request'] as Map?)?['method'] ==
              'POST') {
        throw const FormatException('登录仅一次POST；CSRF准备仅一次GET');
      }
    }
    for (final capability in ['favorites', 'comments']) {
      final spec = value[capability];
      if (spec == null) continue;
      final allowed = capability == 'favorites'
          ? {'list', 'add', 'remove'}
          : {'list', 'send'};
      if (account == null ||
          spec is! Map ||
          spec.keys.any((k) => !allowed.contains(k)) ||
          spec['list'] is! Map) {
        throw FormatException('$capability 需要显式账号和列表契约');
      }
      for (final entry in spec.entries) {
        _validateEndpoint(Map<String, dynamic>.from(entry.value as Map),
            entry.key == 'list' ? '$capability.list' : entry.key.toString());
        if (entry.key != 'list' &&
            (entry.value as Map)['request']['method'] != 'POST') {
          throw const FormatException('账号写操作须为一次POST，不自动重试');
        }
      }
      if (capability == 'favorites' &&
          (spec['add'] == null || spec['remove'] == null)) {
        throw const FormatException('远端收藏需同时声明加入和移除');
      }
    }
    final definition =
        SourceDefinition._(_freeze(value) as Map<String, dynamic>);
    for (final entry in ['search', 'browse', 'detail', 'images', 'preview']) {
      final endpoint = definition.endpoint(entry);
      if (endpoint != null) {
        final uri = Uri.parse((endpoint['request'] as Map)['url'] as String);
        if (!definition.origins('api').contains(uri.origin)) {
          throw const FormatException('请求域未声明');
        }
      }
    }
    if (account is Map) {
      final loginOrigin =
          Uri.parse((account['login'] as Map)['request']['url'] as String)
              .origin;
      for (final step in ['csrf', 'logout']) {
        final endpoint = account[step] as Map?;
        if (endpoint != null &&
            Uri.parse((endpoint['request'] as Map)['url'] as String).origin !=
                loginOrigin) {
          throw const FormatException('账号准备/退出步骤须绑定同一登录origin');
        }
      }
    }
    for (final group in ['account', 'favorites', 'comments']) {
      final spec = value[group] as Map?;
      if (spec == null) continue;
      for (final entry in spec.entries.where((e) => e.value is Map)) {
        final endpoint = entry.value as Map;
        final uri = Uri.parse((endpoint['request'] as Map)['url'] as String);
        final purpose = group == 'account' ? 'auth' : 'api';
        if (!definition.origins(purpose).contains(uri.origin)) {
          throw FormatException('$group 请求域未声明');
        }
      }
    }
    if (definition.updateUrl != null) {
      final uri = Uri.parse(definition.updateUrl!);
      if (!definition.origins('update').contains(uri.origin)) {
        throw const FormatException('更新域未声明');
      }
    }
    return definition;
  }

  static Object? _freeze(Object? value) {
    if (value is Map) {
      return Map<String, dynamic>.unmodifiable(
          value.map((k, v) => MapEntry(k.toString(), _freeze(v))));
    }
    if (value is List) return List<Object?>.unmodifiable(value.map(_freeze));
    return value;
  }

  static void _validateEndpoint(Map<String, dynamic> endpoint, String role) {
    const allowed = {
      'request',
      'format',
      'items',
      'fields',
      'pagination',
      'options',
      'defaultOption',
      'supportsEmpty',
      'label',
      'entries',
      'success'
    };
    if (endpoint.keys.any((k) => !allowed.contains(k))) {
      throw const FormatException('不支持的端点字段');
    }
    if (!{'json', 'html'}.contains(endpoint['format'])) {
      throw const FormatException('响应仅支持 json/html');
    }
    if (endpoint['options'] != null) {
      final options = endpoint['options'];
      if (options is! List || options.length > 32) {
        throw const FormatException('选项列表无效');
      }
      final ids = <String>{};
      for (final option in options) {
        if (option is! Map ||
            option.keys.any((k) => !{'id', 'label'}.contains(k)) ||
            option['id'] is! String ||
            option['label'] is! String ||
            (option['label'] as String).trim().isEmpty ||
            !RegExp(r'^[a-zA-Z0-9_.-]{1,64}$').hasMatch(option['id']) ||
            !ids.add(option['id'])) {
          throw const FormatException('选项须有唯一稳定ID和名称');
        }
      }
      if (endpoint['defaultOption'] != null &&
          !ids.contains(endpoint['defaultOption'])) {
        throw const FormatException('默认选项不在声明列表');
      }
    }
    if (endpoint['entries'] != null) {
      final entries = endpoint['entries'];
      final optionIds = {
        for (final option in endpoint['options'] as List? ?? [])
          (option as Map)['id']
      };
      if (role != 'browse' ||
          entries is! List ||
          entries.isEmpty ||
          entries.length > 16) {
        throw const FormatException('浏览分区声明无效');
      }
      final ids = <String>{};
      for (final entry in entries) {
        if (entry is! Map ||
            entry.keys.any((key) => !{
                  'id',
                  'label',
                  'kind',
                  'options',
                  'defaultOption'
                }.contains(key)) ||
            entry['id'] is! String ||
            !RegExp(r'^[a-zA-Z0-9_.-]{1,64}$').hasMatch(entry['id']) ||
            !ids.add(entry['id']) ||
            entry['label'] is! String ||
            (entry['label'] as String).trim().isEmpty ||
            !{'recommend', 'ranking', 'category'}.contains(entry['kind'])) {
          throw const FormatException('浏览分区需唯一ID、名称与支持的类型');
        }
        final selected = entry['options'] ?? optionIds.toList();
        if (selected is! List ||
            selected.any((id) => !optionIds.contains(id)) ||
            (entry['defaultOption'] != null &&
                !selected.contains(entry['defaultOption']))) {
          throw const FormatException('分区选项需来自端点声明');
        }
      }
    }
    final req = endpoint['request'];
    if (req is! Map ||
        req.keys.any((k) => !{
              'url',
              'method',
              'query',
              'headers',
              'body',
              'bodyType'
            }.contains(k))) {
      throw const FormatException('请求配置无效');
    }
    if (!{'GET', 'POST'}.contains(req['method'] ?? 'GET')) {
      throw const FormatException('仅支持 GET/POST');
    }
    final uri = Uri.tryParse(req['url']?.toString() ?? '');
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.host.contains('{')) {
      throw const FormatException('请求须使用固定 HTTPS 域，参数放在 query/path');
    }
    for (final map in ['headers', 'query', 'body']) {
      if (req[map] != null && req[map] is! Map) {
        throw FormatException('$map 须为对象');
      }
      final values = req[map] as Map? ?? {};
      for (final entry in values.entries) {
        if (role != 'login' &&
            RegExp(r'\{(username|password)\}')
                .hasMatch(entry.value.toString())) {
          throw const FormatException('账密槽只用于登录步骤');
        }
        if (entry.key is! String ||
            entry.value is! String ||
            RegExp(r'[\r\n\x00]').hasMatch('${entry.key}${entry.value}')) {
          throw const FormatException('模板字段无效');
        }
        if (map == 'headers' &&
            RegExp(r'^(host|cookie|authorization|proxy-.*|connection|content-length|transfer-encoding)$',
                    caseSensitive: false)
                .hasMatch(entry.key as String)) {
          throw const FormatException('禁止在普通模板中设置认证/传输头');
        }
        _validateTemplate(entry.value as String);
        if (map == 'query' &&
            RegExp(r'\{(username|password|csrf)\}')
                .hasMatch(entry.value as String)) {
          throw const FormatException('认证秘密不能放进URL');
        }
      }
    }
    _validateTemplate(Uri.decodeComponent(uri.path));
    if (RegExp(r'\{(username|password|csrf)\}')
        .hasMatch(Uri.decodeComponent(uri.path))) {
      throw const FormatException('认证秘密不能放进路径');
    }
    if (!{'json', 'form'}.contains(req['bodyType'] ?? 'json')) {
      throw const FormatException('bodyType 无效');
    }
    final fields = endpoint['fields'];
    if (fields is! Map || fields.isEmpty) {
      throw const FormatException('需声明字段映射');
    }
    for (final mapping in fields.values) {
      if (endpoint['format'] == 'json') {
        if (mapping is! String ||
            (mapping.isNotEmpty && !mapping.startsWith('/'))) {
          throw const FormatException('JSON 字段须为 JSON Pointer');
        }
      } else {
        if (mapping is! Map ||
            mapping.keys
                .any((k) => !{'selector', 'attribute', 'all'}.contains(k)) ||
            mapping['selector'] is! String) {
          throw const FormatException('HTML 字段须为 selector/attribute/all');
        }
      }
    }
    const scalarRoles = {
      'detail',
      'login',
      'logout',
      'csrf',
      'add',
      'remove',
      'send'
    };
    if (endpoint['items'] is String) {
      final path = endpoint['items'] as String;
      if (endpoint['format'] == 'json' &&
          path.isNotEmpty &&
          !path.startsWith('/')) {
        throw const FormatException('items须为JSON Pointer');
      }
      if (endpoint['format'] == 'html') {
        try {
          html.parse('<div></div>').querySelectorAll(path);
        } catch (_) {
          throw const FormatException('无效的HTML选择器');
        }
      }
    }
    if (!scalarRoles.contains(role) && endpoint['items'] is! String) {
      throw const FormatException('列表须声明 items 路径/选择器');
    }
    if (role == 'preview' &&
        !fields.keys.toSet().containsAll({'page', 'thumbnail'})) {
      throw const FormatException('预览缺少page/thumbnail');
    }
    if (role == 'images' && !fields.containsKey('url')) {
      throw const FormatException('图片映射缺少url');
    }
    if (role == 'detail' &&
        !fields.keys.toSet().containsAll({'id', 'title', 'cover'})) {
      throw const FormatException('详情缺少 id/title/cover');
    }
    if (const {'login', 'logout', 'add', 'remove', 'send'}.contains(role)) {
      if (!fields.containsKey('success') ||
          !endpoint.containsKey('success') ||
          !(endpoint['success'] is bool ||
              endpoint['success'] is num ||
              endpoint['success'] is String)) {
        throw const FormatException('写操作需显式成功映射和预期值');
      }
    }
    if (role == 'comments.list' &&
        !fields.keys.toSet().containsAll({'id', 'content'})) {
      throw const FormatException('评论缺少id/content');
    }
    if (role == 'csrf' && !fields.containsKey('csrf')) {
      throw const FormatException('CSRF步骤缺少字段映射');
    }
    if (role == 'search' ||
        role == 'browse' ||
        role == 'favorites.list' ||
        role == 'comments.list') {
      if (role != 'comments.list' &&
          !fields.keys.toSet().containsAll({'id', 'title', 'cover'})) {
        throw const FormatException('列表缺少 id/title/cover');
      }
      final paging = endpoint['pagination'] as Map? ?? const {'mode': 'none'};
      if (paging.keys.any((k) => !{'mode', 'next', 'totalPages'}.contains(k)) ||
          !{'none', 'page'}.contains(paging['mode'])) {
        throw const FormatException('分页仅支持 none/page；不接受未实现游标');
      }
      if (paging['mode'] == 'page' &&
          paging['next'] == null &&
          paging['totalPages'] == null) {
        throw const FormatException('分页须声明 next 或 totalPages');
      }
    }
  }

  static void _validateTemplate(String text) {
    final expression = RegExp(r'\{([^{}]+)\}');
    if (text.replaceAll(expression, '').contains(RegExp(r'[{}]'))) {
      throw const FormatException('参数括号未匹配');
    }
    final slots = expression.allMatches(text);
    for (final slot in slots) {
      if (!{
        'keyword',
        'page',
        'option',
        'entryId',
        'comicId',
        'chapterId',
        'username',
        'password',
        'csrf',
        'content'
      }.contains(slot[1])) {
        throw const FormatException('不支持的参数槽/表达式');
      }
    }
  }

  static void checkTree(Object? root) {
    var count = 0;
    void visit(Object? value, int depth) {
      if (++count > maxNodes || depth > maxDepth) {
        throw const FormatException('JSON 结构超过宿主上限');
      }
      if (value is List) {
        if (value.length > maxListItems) {
          throw const FormatException('列表超过 500 项');
        }
        for (final child in value) {
          visit(child, depth + 1);
        }
      } else if (value is Map) {
        for (final child in value.values) {
          visit(child, depth + 1);
        }
      }
    }

    visit(root, 0);
  }
}

Object? jsonPointer(Object? root, String pointer) {
  if (pointer.isEmpty) return root;
  Object? current = root;
  for (final part in pointer.substring(1).split('/')) {
    final key = part.replaceAll('~1', '/').replaceAll('~0', '~');
    if (current is Map) {
      current = current[key];
    } else if (current is List) {
      final index = int.tryParse(key);
      current = index != null && index >= 0 && index < current.length
          ? current[index]
          : null;
    } else {
      return null;
    }
  }
  return current;
}

class MappedResponse {
  MappedResponse(this.endpoint, String text) {
    if (utf8.encode(text).length > SourceDefinition.maxTextBytes) {
      throw const FormatException('响应过大');
    }
    root = endpoint['format'] == 'json' ? jsonDecode(text) : html.parse(text);
    if (endpoint['format'] == 'json') {
      SourceDefinition.checkTree(root);
    } else if ((root as Document).querySelectorAll('*').length >
        SourceDefinition.maxNodes) {
      throw const FormatException('HTML 节点过多');
    }
  }
  final Map<String, dynamic> endpoint;
  late final Object? root;
  Object? read(Object? node, Object? mapping) {
    if (mapping == null) return null;
    if (endpoint['format'] == 'json') {
      return jsonPointer(node, mapping as String);
    }
    final spec = mapping as Map;
    final selector = spec['selector'] as String;
    final nodes = selector.isEmpty
        ? [node as Element]
        : node is Document
            ? node.querySelectorAll(selector)
            : (node as Element).querySelectorAll(selector);
    String value(Element element) => spec['attribute'] == null
        ? element.text.trim()
        : element.attributes[spec['attribute']] ?? '';
    return spec['all'] == true
        ? nodes.map(value).toList()
        : nodes.isEmpty
            ? null
            : value(nodes.first);
  }

  Map<String, Object?> fields(Object? node) => {
        for (final field in (endpoint['fields'] as Map).entries)
          field.key as String: read(node, field.value)
      };
  List<Object?> items() {
    final selector = endpoint['items'] as String;
    final list = endpoint['format'] == 'json'
        ? jsonPointer(root, selector)
        : (root as Document).querySelectorAll(selector);
    if (list is! List) throw const FormatException('列表映射未取得数组');
    if (list.length > SourceDefinition.maxListItems) {
      throw const FormatException('列表超过宿主上限');
    }
    return list;
  }
}
