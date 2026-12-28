import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/pages/accounts/accounts_page.dart';

class DeclarativeAccountActions extends StatefulWidget {
  const DeclarativeAccountActions(this.runtime, this.comicId, {super.key});
  final DeclarativeRuntime runtime;
  final String comicId;
  @override
  State<DeclarativeAccountActions> createState() =>
      _DeclarativeAccountActionsState();
}

class _DeclarativeAccountActionsState extends State<DeclarativeAccountActions> {
  final _text = TextEditingController();
  List<Map<String, Object?>>? _comments;
  String? _error;
  bool _loading = false, _writing = false;
  int _page = 1;
  bool _hasMore = true;
  int _generation = 0;
  ComicSource get _source => widget.runtime.boundSource!;
  late String _scope;
  bool get _online =>
      identical(_source, ComicSource.find(_source.key)) && _source.isEnabled;
  bool _readCurrent(int generation, ComicSource source, int sourceGeneration) =>
      mounted &&
      generation == _generation &&
      _online &&
      identical(source, _source) &&
      sourceGeneration == source.onlineGeneration;
  @override
  void initState() {
    super.initState();
    _scope = widget.runtime.scope;
    ComicSource.availabilityChanges.addListener(_sourceChanged);
    if (widget.runtime.definition.json['comments'] != null) {
      _loadComments(reset: true);
    }
  }

  @override
  void dispose() {
    _generation++;
    ComicSource.availabilityChanges.removeListener(_sourceChanged);
    _text.dispose();
    super.dispose();
  }

  void _sourceChanged() {
    final scope = widget.runtime.scope;
    if (_scope == scope && _online) return;
    _scope = scope;
    _generation++;
    setState(() {
      _comments = null;
      _loading = false;
      _error = null;
      _page = 1;
      _hasMore = true;
    });
    if (_online && widget.runtime.definition.json['comments'] != null) {
      _loadComments(reset: true);
    }
  }

  Future<void> _loadComments({bool reset = false}) async {
    if (_loading || !_online) return;
    final generation = _generation;
    final source = _source;
    final sourceGeneration = source.onlineGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = reset ? 1 : _page + 1;
      final result = await widget.runtime.comments(widget.comicId, page);
      final items = result.items;
      if (!_readCurrent(generation, source, sourceGeneration)) return;
      setState(() {
        _page = page;
        _comments = reset ? items : [...?_comments, ...items];
        if (_comments!.length > 200) {
          _comments = _comments!.sublist(_comments!.length - 200);
        }
        _hasMore = result.hasNext;
      });
    } catch (_) {
      if (_readCurrent(generation, source, sourceGeneration)) {
        setState(() => _error = '评论加载失败，可重试');
      }
    } finally {
      if (_readCurrent(generation, source, sourceGeneration)) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _writeFavorite(bool adding) async {
    if (_writing || !_online) return;
    if (!adding) {
      final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
                  title: const Text('移除远端收藏'),
                  content: const Text('确认从该源账号的收藏中移除此作品？'),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: const Text('取消')),
                    FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: const Text('确认'))
                  ]));
      if (confirmed != true || !mounted) return;
    }
    setState(() => _writing = true);
    final source = _source;
    final generation = source.onlineGeneration;
    final ticket = beginOperationFeedback(context, '正在提交远端收藏…',
        identityIsCurrent: () =>
            mounted && _online && source.onlineGeneration == generation,
        // 042：这是生产上唯一「异步 begin → finish」的收藏路径，
        // 方向直接决定播完整 D 方案还是只淡出。
        favoriteTarget: adding);
    try {
      final result = await widget.runtime.writeFavorite(widget.comicId, adding);
      if (ticket.isCurrent) {
        ticket.finish(
            result.success
                ? (adding ? '已加入远端收藏' : '已移除远端收藏')
                : result.errorMessageWithoutNull,
            status: result.success
                ? OperationFeedbackStatus.success
                : OperationFeedbackStatus.failed);
      }
    } finally {
      ticket.cancel();
      if (mounted) setState(() => _writing = false);
    }
  }

  Future<void> _sendComment() async {
    if (_writing || !_online) return;
    setState(() => _writing = true);
    final source = _source;
    final generation = source.onlineGeneration;
    final ticket = beginOperationFeedback(context, '正在发送评论…',
        identityIsCurrent: () =>
            mounted && _online && source.onlineGeneration == generation);
    try {
      final result =
          await widget.runtime.sendComment(widget.comicId, _text.text);
      if (ticket.isCurrent) {
        ticket.finish(result.success ? '评论已发送' : result.errorMessageWithoutNull,
            status: result.success
                ? OperationFeedbackStatus.success
                : OperationFeedbackStatus.failed);
      }
      if (result.success && mounted && ticket.isCurrent) {
        _text.clear();
        await _loadComments(reset: true);
      }
    } finally {
      ticket.cancel();
      if (mounted) setState(() => _writing = false);
    }
  }

  @override
  Widget build(BuildContext context) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (!_online) const ListTile(title: Text('源已停用或替换，重新打开详情后可继续账号操作')),
        if (!_source.isLoggedIn)
          ListTile(
              title: const Text('登录后可使用远端账号操作'),
              trailing: const Icon(Icons.manage_accounts),
              onTap: () async {
                await Navigator.push(context,
                    MaterialPageRoute(builder: (_) => const AccountsPage()));
                if (mounted) setState(() {});
              }),
        if (widget.runtime.definition.json['favorites'] != null)
          Wrap(spacing: 8, children: [
            OutlinedButton.icon(
                onPressed: _writing || !_online || !_source.isLoggedIn
                    ? null
                    : () => _writeFavorite(true),
                icon: const Icon(Icons.favorite_border),
                label: const Text('加入远端收藏')),
            TextButton(
                onPressed: _writing || !_online || !_source.isLoggedIn
                    ? null
                    : () => _writeFavorite(false),
                child: const Text('移除远端收藏')),
          ]),
        if (widget.runtime.definition.json['comments'] != null) ...[
          const ListTile(title: Text('评论')),
          if (_error != null)
            ListTile(
                title: Text(_error!),
                trailing: TextButton(
                    onPressed: () => _loadComments(reset: _comments == null),
                    child: const Text('重试'))),
          for (final comment in _comments ?? <Map<String, Object?>>[])
            ListTile(
                title: Text(comment['author']?.toString() ?? ''),
                subtitle: Text(comment['content']?.toString() ?? '')),
          if (_loading) const LinearProgressIndicator(),
          if (!_loading && _online && _hasMore)
            TextButton(
                onPressed: () => _loadComments(reset: _comments == null),
                child: const Text('加载更多评论')),
          if ((widget.runtime.definition.json['comments'] as Map)['send'] !=
              null) ...[
            TextField(
                controller: _text,
                maxLength: 2000,
                maxLines: 3,
                decoration: const InputDecoration(labelText: '评论内容')),
            Align(
                alignment: Alignment.centerRight,
                child: FilledButton(
                    onPressed: _writing || !_online || !_source.isLoggedIn
                        ? null
                        : _sendComment,
                    child: const Text('发送评论'))),
          ],
        ],
      ]);
}
