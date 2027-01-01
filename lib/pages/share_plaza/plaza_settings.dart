import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/tools/translations.dart';

import 'plaza_account.dart';
import 'plaza_preferences.dart';

/// 嵌入设置的单栏或双栏内容区，外层统一提供标题和滚动。
class PlazaSettingsPage extends StatefulWidget {
  const PlazaSettingsPage({super.key});

  @override
  State<PlazaSettingsPage> createState() => _PlazaSettingsPageState();
}

class _PlazaSettingsPageState extends State<PlazaSettingsPage> {
  final _prefs = PlazaPreferences.instance;
  bool _writing = false;

  @override
  void initState() {
    super.initState();
    unawaited(_prefs.load());
  }

  Future<void> _save(Future<void> Function() action) async {
    if (_writing) return;
    setState(() => _writing = true);
    try {
      await action();
    } catch (_) {
      if (mounted) {
        showOperationFeedback(context, '保存失败，请重试'.tl,
            kind: OperationFeedbackKind.hint,
            status: OperationFeedbackStatus.failed);
      }
    } finally {
      if (mounted) setState(() => _writing = false);
    }
  }

  Future<void> _editAddress() async {
    await _prefs.load();
    if (!mounted) return;
    final address = await showDialog<String>(
      context: context,
      builder: (_) => _AddressDialog(initial: _prefs.endpoint),
    );
    if (!mounted || address == null || address == _prefs.endpoint) return;
    if (_prefs.endpoint.isNotEmpty) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('更换广场服务？'.tl),
          content: Text('更改地址后，本机当前广场登录会失效。连接新服务前，请确认地址可信。'.tl),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text('取消'.tl)),
            FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text('确认更换'.tl)),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
    }
    await _save(() => _prefs.setEndpoint(address));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _prefs,
      builder: (context, _) => Column(
        children: [
          SwitchListTile(
            title: Text('显示广场 tab'.tl),
            value: _prefs.visible,
            onChanged: _writing
                ? null
                : (value) => _save(() => _prefs.setVisible(value)),
          ),
          SwitchListTile(
            title: Text('探索/广场 tab合并交互'.tl),
            subtitle: Text(
                (_prefs.visible ? '再次点按底栏当前入口，在探索和广场之间切换。' : '先打开「显示广场 tab」。')
                    .tl),
            value: _prefs.merged,
            onChanged: !_prefs.visible || _writing
                ? null
                : (value) => _save(() => _prefs.setMerged(value)),
          ),
          const Divider(),
          ListTile(
            title: Text('广场服务地址'.tl),
            subtitle: Text(
                _prefs.endpoint.isEmpty ? '离线，仅使用本机草稿'.tl : _prefs.endpoint),
            trailing: const Icon(Icons.edit_outlined),
            onTap: _writing ? null : _editAddress,
          ),
          ListTile(
            title: Text('广场账号'.tl),
            trailing: const Icon(Icons.chevron_right),
            onTap:
                _writing ? null : () async => await showPlazaAccount(context),
          ),
        ],
      ),
    );
  }
}

class _AddressDialog extends StatefulWidget {
  const _AddressDialog({required this.initial});
  final String initial;
  @override
  State<_AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<_AddressDialog> {
  late final _editor = TextEditingController(text: widget.initial);
  String? _error;

  @override
  void dispose() {
    _editor.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      Navigator.pop(context, PlazaPreferences.normalizeEndpoint(_editor.text));
    } on FormatException catch (e) {
      setState(() => _error = e.message.tl);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text('广场服务地址'.tl),
        scrollable: true,
        content: TextField(
          controller: _editor,
          keyboardType: TextInputType.url,
          autocorrect: false,
          onSubmitted: (_) => _submit(),
          decoration: InputDecoration(
            hintText: 'https://…',
            helperText: '填写可信的服务根地址。清空后离线使用。'.tl,
            helperMaxLines: 3,
            errorText: _error,
            errorMaxLines: 3,
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: Text('取消'.tl)),
          FilledButton(onPressed: _submit, child: Text('保存'.tl)),
        ],
      );
}
