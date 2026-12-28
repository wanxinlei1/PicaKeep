// JS 自定义源管理页：列出已安装的源，支持从本地 `.js` 文件安装、从源仓库安装与删除。
//
// ## 这一页现在是什么
//
// 2026-12-11（101 计划）起，「设置 → 漫画源」顶部改成 venera 的完整添加区，四个
// 按钮各自打开一个**专门的**页面：
//
// * 「使用配置文件」→ [JsSourcesPage]（本文件，保留 `.js` 文件导入 + 已装源清单）；
// * 「漫画源列表」→ `SourceRepositoryPage`（源仓库选择页）。
//
// 改动前这里还有第三行「从仓库导入」，点开是一个写着「P1 支持」的空对话框——那是
// 本次要消灭的占位。现在它真的能用了，作为**本页第三条入口**保留：用户从"管理已装
// 源"这一页进来时，通常也想再装一两个，没必要退回漫画源页再点一次。
//
// 「配置文件」这个叫法来自 venera 的 `Use a config file`：对用户来说一个 `.js`
// 源文件就是一份配置。
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/pages/settings/source_repository_page.dart';

class JsSourcesPage extends StatefulWidget {
  const JsSourcesPage({super.key});

  @override
  State<JsSourcesPage> createState() => _JsSourcesPageState();
}

class _JsSourcesPageState extends State<JsSourcesPage> {
  /// 能力名 → 界面文字；未登记的能力原样显示。
  static const _capabilityLabels = {
    'search': '搜索',
    'explore': '探索',
    'comic': '详情',
    'account': '账号',
    'favorites': '收藏',
    'category': '分类',
  };

  @override
  Widget build(BuildContext context) {
    final records = JsSources.index.values.toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    return Scaffold(
      appBar: AppBar(title: const Text('JS 自定义源')),
      body: ListView(
        children: [
          if (records.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 32, horizontal: 16),
              child: Text('还没有安装任何 JS 源', textAlign: TextAlign.center),
            )
          else
            ...records.map(_buildTile),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.file_open_outlined),
            title: const Text('从文件导入'),
            subtitle: const Text('选择本地的 .js 源文件'),
            onTap: _importFromFile,
          ),
          ListTile(
            leading: const Icon(Icons.cloud_download_outlined),
            title: const Text('从源仓库安装'),
            subtitle: const Text('浏览 venera 官方源仓库（或自定义 index.json），一键安装'),
            onTap: _openSourceRepository,
          ),
        ],
      ),
    );
  }

  Widget _buildTile(JsSourceRecord record) {
    final caps = record.declaredCapabilities
        .map((cap) => _capabilityLabels[cap] ?? cap)
        .join('/');
    return ListTile(
      title: Text(record.name),
      subtitle: Text(
          'v${record.version} · ${record.key}${caps.isEmpty ? '' : ' · $caps'}'),
      trailing: IconButton(
          icon: const Icon(Icons.delete_outline),
          tooltip: '删除该源',
          onPressed: () => _confirmRemove(record)),
    );
  }

  Future<void> _openSourceRepository() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const SourceRepositoryPage()),
    );
    // 仓库页里可能装了新源：回来刷新一次清单。
    if (mounted) setState(() {});
  }

  Future<void> _confirmRemove(JsSourceRecord record) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除 JS 源'),
        content: Text('确定删除「${record.name}」吗？该源保存的数据也会一并移除。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('删除')),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await JsSources.remove(record.key);
    } catch (error) {
      Log.error('JS源', '删除 ${record.key} 失败：$error');
      _showMessage('删除失败，见日志');
      return;
    }
    ComicSource.refreshJsSourceRegistrations(); // 热注册，免重启。
    if (mounted) setState(() {});
  }

  Future<void> _importFromFile() async {
    if (JsSources.rootDir == null) {
      _showMessage('存储未初始化，请重启应用后再试');
      return;
    }
    final String? path;
    try {
      final result = await FilePicker.platform
          .pickFiles(type: FileType.custom, allowedExtensions: ['js']);
      path = result?.files.single.path;
    } catch (error) {
      Log.error('JS源', '打开文件选择器失败：$error');
      _showMessage('打开文件选择器失败，见日志');
      return;
    }
    if (path == null || !mounted) return;
    final fileName = path.split(Platform.pathSeparator).last;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('安装 JS 源'),
        content: Text(
            '文件：$fileName\n\nJS 源是第三方代码，可访问网络并读写本源的存储。只安装你信任的源。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('安装')),
        ],
      ),
    );
    if (confirmed != true) return;
    final String text;
    try {
      text = await File(path).readAsString();
    } catch (error) {
      Log.error('JS源', '读取 $fileName 失败：$error');
      _showMessage('读取文件失败，见日志');
      return;
    }
    final key = await JsSources.install(text, sourceUrl: path);
    if (key == null) {
      _showMessage('安装失败，见日志');
      return;
    }
    ComicSource.refreshJsSourceRegistrations(); // 热注册，免重启。
    if (!mounted) return;
    setState(() {});
    _showMessage('已安装：$key');
  }

  void _showMessage(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }
}
