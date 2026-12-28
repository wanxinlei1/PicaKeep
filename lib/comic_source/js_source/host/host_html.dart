// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
import 'package:html/dom.dart';
import 'package:html/parser.dart';

/// 一个引擎独占一份 DOM 句柄表，临时安装引擎也有独立的所有权。
/// 只有整数序号在同一 isolate 内共享，不会保留其他实例的节点。
class HtmlNodeStore {
  /// 整数 handle 到 DOM 节点的映射。
  ///
  /// JS 侧只持有整数句柄，避免整棵树在引擎与宿主之间来回序列化。
  final Map<int, Node> _nodes = {};

  /// 节点到 handle 的反查表：同一节点只占用一个句柄，避免反复取子节点撑大句柄表。
  final Map<Node, int> _handleOf = {};

  /// 下一个可用 handle；释放后不回退，避免旧句柄误指向新节点。
  static int _nextHandle = 1;

  /// 把节点登记进句柄表，返回 handle。
  int registerNode(Node node) {
    final handle = _nextHandle++;
    _nodes[handle] = node;
    _handleOf[node] = handle;
    return handle;
  }

  /// 取节点已有 handle；没有才登记，保证同一节点不会占用多个句柄。
  int handleOf(Node node) => _handleOf[node] ?? registerNode(node);

  /// 按 handle 取节点；handle 不存在时抛 [ArgumentError]。
  Node nodeOf(Object? handle) {
    final id = _asHandle(handle);
    final node = _nodes[id];
    if (node == null) {
      throw ArgumentError.value(handle, 'handle', '无效的节点句柄：$id');
    }
    return node;
  }

  /// 释放一个 handle；handle 不存在时抛 [ArgumentError]。
  void releaseNode(int handle) {
    final node = _nodes.remove(handle);
    if (node == null) {
      throw ArgumentError.value(handle, 'handle', '无效的节点句柄：$handle');
    }
    // 同一节点可能因重复 registerNode 留有多条记录，只清指向当前 handle 的映射。
    if (_handleOf[node] == handle) _handleOf.remove(node);
  }

  /// 释放本引擎持有的全部节点。重复清理安全，不重用已发出的句柄。
  void releaseAllNodes() {
    _nodes.clear();
    _handleOf.clear();
  }

  /// 处理 JS 漫画源通过 sendMessage 发来的 Html 操作。
  ///
  /// 已含解析、查询与节点属性读取；其余 DOM 条目由后续批次追加。
  Object? handleMessage(Map<dynamic, dynamic> message) {
    final op = message['op'];
    if (op is! String) {
      throw ArgumentError.value(op, 'op', 'Html 操作名必须是字符串');
    }
    switch (op) {
      case 'parse':
        return registerNode(parse(_stringArg(message, 'html')));
      case 'querySelector':
        return _registerNullable(
          _selectFirst(
              nodeOf(message['parentHandle']), _stringArg(message, 'selector')),
        );
      case 'querySelectorAll':
        final elements = _selectAll(
          nodeOf(message['parentHandle']),
          _stringArg(message, 'selector'),
        );
        return elements.map(registerNode).toList();
      case 'getElementById':
        return _registerNullable(
          _elementById(
              nodeOf(message['parentHandle']), _stringArg(message, 'id')),
        );
      case 'dispose':
        releaseNode(_asHandle(message['handle']));
        return null;
      case 'nodeType':
        return _nodeTypeOf(nodeOf(message['handle']));
      case 'text':
        return _textOf(nodeOf(message['handle']));
      case 'attributes':
        return _attributesOf(nodeOf(message['handle']));
      case 'children':
        return _childrenOf(nodeOf(message['handle']));
      case 'nodes':
        return _nodesOf(nodeOf(message['handle']));
      case 'parent':
        return _parentOf(nodeOf(message['handle']));
      case 'innerHtml':
        return _innerHtmlOf(nodeOf(message['handle']));
      case 'classNames':
        return _classNamesOf(nodeOf(message['handle']));
      case 'id':
        return _idOf(nodeOf(message['handle']));
      case 'localName':
        return _localNameOf(nodeOf(message['handle']));
      case 'previousSibling':
        return _siblingOf(nodeOf(message['handle']), next: false);
      case 'nextSibling':
        return _siblingOf(nodeOf(message['handle']), next: true);
      default:
        throw UnsupportedError('未实现的 Html 操作：$op');
    }
  }

  /// 查询首个匹配元素；未命中是正常语义，返回 null。
  Element? _selectFirst(Node parent, String selector) => switch (parent) {
        Document node => node.querySelector(selector),
        Element node => node.querySelector(selector),
        _ => throw _parentError(parent),
      };

  /// 查询全部匹配元素。
  List<Element> _selectAll(Node parent, String selector) => switch (parent) {
        Document node => node.querySelectorAll(selector),
        Element node => node.querySelectorAll(selector),
        _ => throw _parentError(parent),
      };

  /// 按 id 查询：Document 用原生实现；Element 退化为作用域内 `#id` 查询。
  Element? _elementById(Node parent, String id) => switch (parent) {
        Document node => node.getElementById(id),
        Element node => node.querySelector('#$id'),
        _ => throw _parentError(parent),
      };

  /// 可空节点登记：null 直接透传，不生成句柄。
  int? _registerNullable(Element? element) =>
      element == null ? null : registerNode(element);

  /// 查询类操作要求 parentHandle 指向 Document 或 Element。
  ArgumentError _parentError(Node parent) => ArgumentError.value(
        parent,
        'parentHandle',
        '只有 Document/Element 支持查询，实际是 ${parent.runtimeType}',
      );

  /// 节点文本：Element 取整棵子树的文本，Text 取自身内容，其余为空串。
  String _textOf(Node node) => switch (node) {
        Element n => n.text,
        Text n => n.text,
        _ => '',
      };

  /// Element 的属性表，键值统一转成 String；非 Element 返回空表。
  Map<String, String> _attributesOf(Node node) {
    if (node is! Element) return const <String, String>{};
    return {
      for (final entry in node.attributes.entries)
        entry.key.toString(): entry.value.toString(),
    };
  }

  /// Element 的元素子节点句柄；非 Element 返回空列表。
  List<int> _childrenOf(Node node) =>
      node is Element ? node.children.map(handleOf).toList() : const <int>[];

  /// 全部子节点（含文本节点）的句柄；Text 等叶子节点返回空列表。
  List<int> _nodesOf(Node node) => node.nodes.map(handleOf).toList();

  /// 父节点句柄；Document 等没有父节点的返回 null。
  int? _parentOf(Node node) {
    final parent = node.parentNode;
    return parent == null ? null : handleOf(parent);
  }

  /// Element 的内部 HTML；非 Element 返回空串。
  String _innerHtmlOf(Node node) => node is Element ? node.innerHtml : '';

  /// Element 的 class 列表；非 Element 返回空列表。
  List<String> _classNamesOf(Node node) =>
      node is Element ? node.classes.toList() : const <String>[];

  /// Element 的 id；非 Element 返回空串。
  String _idOf(Node node) => node is Element ? node.id : '';

  /// 标签名：Element 用 localName，Text 为 `#text`，其余为空串。
  String _localNameOf(Node node) => switch (node) {
        Element n => n.localName ?? '',
        Text() => '#text',
        _ => '',
      };

  /// 节点类型，取值与 venera 的 HtmlNode.type 一致：
  /// "text" / "element" / "comment" / "document" / "unknown"。
  String _nodeTypeOf(Node node) {
    if (node is Element) return 'element';
    if (node is Text) return 'text';
    if (node is Comment) return 'comment';
    if (node is Document) return 'document';
    return 'unknown';
  }

  /// 相邻兄弟节点句柄：[next] 为 true 取后一个，否则取前一个，没有则为 null。
  int? _siblingOf(Node node, {required bool next}) {
    final parent = node.parentNode;
    if (parent == null) return null;
    final siblings = parent.nodes;
    final index = siblings.indexOf(node);
    if (index < 0) return null;
    final target = index + (next ? 1 : -1);
    if (target < 0 || target >= siblings.length) return null;
    return handleOf(siblings[target]);
  }

  /// 宽泛解析 JS 传来的整数 handle（int / double / 数字字符串）。
  int _asHandle(Object? value) {
    if (value is int) return value;
    if (value is double &&
        value.isFinite &&
        value == value.truncateToDouble()) {
      return value.toInt();
    }
    if (value is String) {
      final parsed = int.tryParse(value.trim());
      if (parsed != null) return parsed;
    }
    throw ArgumentError.value(value, 'handle', '节点句柄必须是整数');
  }

  /// 读取必填字符串参数，缺失或类型不符即抛 [ArgumentError]。
  String _stringArg(Map<dynamic, dynamic> message, String key) {
    final value = message[key];
    if (value is String) return value;
    throw ArgumentError.value(value, key, 'Html 参数 $key 必须是字符串');
  }
}
