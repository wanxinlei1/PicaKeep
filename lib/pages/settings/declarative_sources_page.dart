import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/explore/explore_snapshot_store.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/declarative/definition.dart';
import 'package:picakeep/comic_source/declarative/store.dart';
import 'package:picakeep/comic_source/declarative/transport.dart';

class DeclarativeSourcesPage extends StatefulWidget {
  const DeclarativeSourcesPage({super.key});
  @override
  State<DeclarativeSourcesPage> createState() => _DeclarativeSourcesPageState();
}

class _DeclarativeSourcesPageState extends State<DeclarativeSourcesPage> {
  bool _busy = false;
  String? _error;
  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      if (mounted) setState(() => _error = null);
    } catch (e) {
      if (mounted) {
        setState(() =>
            _error = e is FormatException ? e.message : '操作失败，原安装与本地资料已保留');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _url(String title, {String? initial}) async {
    return showDialog<String>(
        context: context,
        builder: (_) => _SourceTextDialog(
            title: title, initial: initial ?? '', multiline: false));
  }

  Future<String> _download(String raw) async {
    final uri = Uri.parse(raw);
    if (uri.scheme != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
      throw const FormatException('仅支持公开 HTTPS 配置地址');
    }
    // Anonymous, bounded source/registry download, through the same pinned transport.
    final template = {
      'schemaVersion': 1,
      'sourceKey': 'custom_download',
      'name': '配置读取',
      'revision': '1',
      'origins': {
        'api': [uri.origin],
        'image': [uri.origin],
        'update': [uri.origin]
      },
      'search': {
        'format': 'json',
        'items': '',
        'fields': {'id': '/id', 'title': '/title', 'cover': '/cover'},
        'request': {'url': '${uri.origin}/'}
      },
      'detail': {
        'format': 'json',
        'fields': {'id': '/id', 'title': '/title', 'cover': '/cover'},
        'request': {'url': '${uri.origin}/'}
      },
      'images': {
        'format': 'json',
        'items': '',
        'fields': {'url': '/url'},
        'request': {'url': '${uri.origin}/'}
      }
    };
    final transport =
        DeclarativeTransport(SourceDefinition.parse(jsonEncode(template)));
    try {
      return await transport.text(uri,
          purpose: 'update', limit: SourceDefinition.maxDefinitionBytes);
    } finally {
      transport.close();
    }
  }

  Future<void> _install(String text, String provenance,
      {bool update = false}) async {
    final definition = SourceDefinition.parse(text);
    final old = DeclarativeSources.store.installed[definition.key];
    if (old != null &&
        update &&
        old.provenance != 'local' &&
        provenance == 'local') {
      provenance = old.provenance;
    }
    final retired = old == null
        ? DeclarativeSources.store.tombstones
            .where((record) =>
                record['sourceKey'] == definition.key &&
                record['provenance'] == provenance &&
                DeclarativeSourceStore.matchingOrigins(
                    record['origins'], definition.json['origins']))
            .lastOrNull
        : null;
    var restore = false;
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
                title: Text(
                    update ? '更新 ${definition.name}' : '安装 ${definition.name}'),
                content: SingleChildScrollView(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(
                      '修订：${definition.revision}\n来源：$provenance\n网络域：\n${(definition.json['origins'] as Map).values.expand((x) => x as List).toSet().join('\n')}\n\n能力：${[
                    'search',
                    'browse',
                    'detail',
                    'images',
                    'preview',
                    'account',
                    'favorites',
                    'comments'
                  ].where((key) => definition.json[key] != null).join('、')}\n${old != null ? '更新将保留安装身份；已有任务固定旧修订，不兼容时暂停。请核对新增网络域和账号权限。' : ''}\n仅校验了配置，尚未验证网站。'),
                  if (retired != null)
                    StatefulBuilder(
                        builder: (context, setDialogState) => CheckboxListTile(
                            value: restore,
                            onChanged: (value) =>
                                setDialogState(() => restore = value == true),
                            title: const Text('恢复匹配的旧安装身份和账号'),
                            subtitle: Text(
                                '来源和网络域已匹配：${retired['installationId']}。勾选才会使用原账号；旧修订任务仍需核对。')))
                ])),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c, false),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(c, true),
                      child: Text(update ? '确认更新' : '确认安装'))
                ]));
    if (confirmed != true) return;
    await DeclarativeSources.install(definition,
        provenance: provenance,
        update: update,
        restoreInstallationId:
            restore ? retired!['installationId'] as String : null);
  }

  Future<void> _local({InstalledDeclarativeSource? target}) async {
    final result = await FilePicker.platform
        .pickFiles(type: FileType.custom, allowedExtensions: ['json']);
    final path = result?.files.single.path;
    if (path == null) return;
    final file = File(path);
    if (await file.length() > SourceDefinition.maxDefinitionBytes) {
      throw const FormatException('源配置超过 256 KiB');
    }
    final text = await file.readAsString();
    final def = SourceDefinition.parse(text);
    if (target != null && def.key != target.definition.key) {
      throw const FormatException('重新导入的源标识不一致');
    }
    await _install(text, 'local',
        update: DeclarativeSources.store.installed.containsKey(def.key));
  }

  Future<void> _directory() async {
    final url = await _url('声明式源目录');
    if (url == null) return;
    final value = jsonDecode(await _download(url));
    if (value is! Map ||
        value['schemaVersion'] != 1 ||
        value['sources'] is! List ||
        (value['sources'] as List).length > 100) {
      throw const FormatException('目录须为 schemaVersion:1 和 sources 数组');
    }
    if (!mounted) return;
    final selected = await showDialog<String>(
        context: context,
        builder: (c) => AlertDialog(
                title: const Text('选择一个源'),
                content: SizedBox(
                    width: 480,
                    height: 350,
                    child: ListView(children: [
                      for (final raw in value['sources'] as List)
                        ListTile(
                            title:
                                Text((raw as Map)['name']?.toString() ?? '未命名'),
                            subtitle: Text(raw['url']?.toString() ?? ''),
                            onTap: () =>
                                Navigator.pop(c, raw['url']?.toString()))
                    ])),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c),
                      child: const Text('取消'))
                ]));
    if (selected != null) await _install(await _download(selected), selected);
  }

  Future<void> _update(InstalledDeclarativeSource source) async {
    if (source.definition.updateUrl == null) {
      await _local(target: source);
      return;
    }
    final url = source.definition.updateUrl!;
    final text = await _download(url);
    final candidate = SourceDefinition.parse(text);
    if (candidate.key != source.definition.key) {
      throw const FormatException('更新源标识不一致');
    }
    await _install(text, source.provenance, update: true);
  }

  Future<void> _remove(InstalledDeclarativeSource source) async {
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
                title: const Text('移除源定义'),
                content: Text(
                    '停止 ${source.definition.name} 的在线入口并暂停任务。下载、收藏、历史和源数据将保留。'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c, false),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(c, true),
                      child: const Text('移除定义'))
                ]));
    if (confirmed == true) {
      await DeclarativeSources.remove(source.definition.key);
      // 源已移除：磁盘上它的探索快照不再可信，顺手清掉。
      // 为什么落在页面层而不是 `comic_source/declarative/bindings.dart` 的
      // `remove` 里：那会让 `lib/comic_source/` 反向依赖 `lib/foundation/explore/`，
      // 是新的分层倒置。此处直接 await（本函数已是 async，且不是热路径）。
      await ExploreSnapshotStore.instance.clearForSource(source.definition.key);
    }
  }

  Future<void> _edit(InstalledDeclarativeSource source) async {
    final text = await showDialog<String>(
        context: context,
        builder: (_) => _SourceTextDialog(
            title: '编辑 ${source.definition.name} 定义',
            initial: const JsonEncoder.withIndent('  ')
                .convert(source.definition.json),
            multiline: true));
    if (text == null) return;
    if (SourceDefinition.parse(text).key != source.definition.key) {
      throw const FormatException('编辑不能改变稳定源标识');
    }
    await _install(text, source.provenance, update: true);
  }

  Future<void> _export(InstalledDeclarativeSource source) async {
    // Configuration only. Runtime credentials live at a separate installation path.
    final text =
        const JsonEncoder.withIndent('  ').convert(source.definition.json);
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('源定义 JSON 已复制，可保存为 .json；未包含账号数据')));
    }
  }

  Future<void> _clearCredentials(InstalledDeclarativeSource source) async {
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
                title: Text('清除 ${source.definition.name} 的本地账号'),
                content: const Text('仅清除此安装的认证字段与独立 Cookie，保留源偏好、下载、收藏和历史。'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c, false),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(c, true),
                      child: const Text('清除本源账号'))
                ]));
    if (confirmed == true) {
      await DeclarativeSources.clearCredentials(source.definition.key);
    }
  }

  Future<void> _action(String action, InstalledDeclarativeSource source) async {
    switch (action) {
      case 'edit':
        await _edit(source);
      case 'export':
        await _export(source);
      case 'credentials':
        await _clearCredentials(source);
      case 'enabled':
        await ComicSourcePreferences.setEnabled(
            ComicSource.require(source.definition.key),
            !ComicSource.require(source.definition.key).isEnabled);
      case 'remove':
        await _remove(source);
      case 'update':
        await _update(source);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
      appBar: AppBar(title: const Text('声明式自定义源')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        const Text('导入 JSON 配置，完成浏览、搜索、阅读、本地收藏和下载。旧 JS、动态签名、图片解密及脚本挑战不受支持。'),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          FilledButton.icon(
              onPressed: _busy ? null : () => _run(() => _local()),
              icon: const Icon(Icons.file_open_outlined),
              label: const Text('本地 JSON')),
          OutlinedButton(
              onPressed: _busy
                  ? null
                  : () => _run(() async {
                        final url = await _url('配置 URL');
                        if (url != null) {
                          await _install(await _download(url), url);
                        }
                      }),
              child: const Text('配置 URL')),
          OutlinedButton(
              onPressed: _busy ? null : () => _run(_directory),
              child: const Text('声明式目录'))
        ]),
        if (_busy) const LinearProgressIndicator(),
        if (_error != null)
          Text(_error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error)),
        for (final error in DeclarativeSources.store.errors) Text(error),
        for (final source in DeclarativeSources.store.installed.values)
          ListTile(
              title: Text(source.definition.name),
              subtitle: Text(
                  '${source.definition.key} · ${source.definition.revision} · ${ComicSource.find(source.definition.key)?.isEnabled == true ? '已启用' : '已停用'}'),
              trailing: PopupMenuButton<String>(
                  enabled: !_busy,
                  onSelected: (action) => _run(() => _action(action, source)),
                  itemBuilder: (_) => [
                        const PopupMenuItem(
                            value: 'update', child: Text('校验并更新 / 重新导入')),
                        const PopupMenuItem(
                            value: 'edit', child: Text('编辑定义并校验')),
                        const PopupMenuItem(
                            value: 'export', child: Text('复制定义 JSON')),
                        PopupMenuItem(
                            value: 'enabled',
                            child: Text(ComicSource.find(source.definition.key)
                                        ?.isEnabled ==
                                    true
                                ? '停用在线入口'
                                : '启用在线入口')),
                        if (source.definition.json['account'] != null)
                          const PopupMenuItem(
                              value: 'credentials', child: Text('清除本源账号')),
                        const PopupMenuItem(
                            value: 'remove', child: Text('移除定义'))
                      ]))
      ]));
}

/// The dialog owns its controller until its exit transition is unmounted.
/// Popping its route completes showDialog before that transition has finished.
class _SourceTextDialog extends StatefulWidget {
  const _SourceTextDialog(
      {required this.title, required this.initial, required this.multiline});
  final String title;
  final String initial;
  final bool multiline;
  @override
  State<_SourceTextDialog> createState() => _SourceTextDialogState();
}

class _SourceTextDialogState extends State<_SourceTextDialog> {
  late final _controller = TextEditingController(text: widget.initial);
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
          title: Text(widget.title),
          content: widget.multiline
              ? SizedBox(
                  width: 680,
                  height: 450,
                  child: TextField(
                      controller: _controller,
                      maxLines: null,
                      expands: true,
                      decoration: const InputDecoration(
                          helperText: '提交前重新校验；定义不包含运行账号和 Cookie')))
              : TextField(
                  controller: _controller,
                  decoration: const InputDecoration(labelText: 'HTTPS URL')),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(
                    context,
                    widget.multiline
                        ? _controller.text
                        : _controller.text.trim()),
                child: Text(widget.multiline ? '校验权限' : '读取'))
          ]);
}
