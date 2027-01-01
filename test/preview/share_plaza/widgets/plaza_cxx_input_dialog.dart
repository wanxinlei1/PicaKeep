/// Comiket 场次输入对话框：右侧下拉「C[输入]」使用。
///
/// 接受 `C110`、`c110` 或 `110`，统一规范成 `C110`（整数去前导零）；非法输入
/// 留在对话框里就地报错。自定义场次只作为筛选值，不写入固定词表；没有命中
/// 清单时由广场的筛选空态承接。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';

Future<String?> showPlazaCxxInputDialog(
  BuildContext context, {
  required String? currentEvent,
}) {
  return showDialog<String>(
    context: context,
    builder: (BuildContext dialogContext) =>
        _PlazaCxxInputDialog(currentEvent: currentEvent),
  );
}

class _PlazaCxxInputDialog extends StatefulWidget {
  const _PlazaCxxInputDialog({required this.currentEvent});

  final String? currentEvent;

  @override
  State<_PlazaCxxInputDialog> createState() => _PlazaCxxInputDialogState();
}

class _PlazaCxxInputDialogState extends State<_PlazaCxxInputDialog> {
  late final TextEditingController _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    final String? current = widget.currentEvent;
    _controller = TextEditingController(
      text: current != null &&
              current != 'C108' &&
              current != 'C109' &&
              current != 'C110'
          ? current
          : '',
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final String raw = _controller.text.trim();
    final RegExpMatch? match = RegExp(r'^[cC]?\s*(\d{1,4})$').firstMatch(raw);
    if (match == null) {
      setState(() => _error = '场次格式如 C110 或 110');
      return;
    }
    final int number = int.parse(match.group(1)!);
    if (number <= 0) {
      setState(() => _error = '场次格式如 C110 或 110');
      return;
    }
    Navigator.of(context).pop('C$number');
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return AlertDialog(
      key: const ValueKey<String>('plaza-cxx-input-dialog'),
      title: const Text('输入 Comiket 场次'),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              '输入漫展场次编号，比如 C110 或直接填 110。',
              style: PlazaType.bodySmall(
                context,
                color: cs.onSurfaceVariant,
              ).copyWith(fontSize: 12.5, height: 1.5),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey<String>('plaza-cxx-input-field'),
              controller: _controller,
              autofocus: true,
              maxLength: 6,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              decoration: InputDecoration(
                hintText: '例如 C110 / 110',
                errorText: _error,
                counterText: '',
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('plaza-cxx-input-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey<String>('plaza-cxx-input-confirm'),
          onPressed: _submit,
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 48),
          ),
          child: const Text('确定'),
        ),
      ],
    );
  }
}
