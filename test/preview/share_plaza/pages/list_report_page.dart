/// 举报清单页：普通用户从详情顶栏进入，填写必填理由后提交给管理员。
///
/// 预览里直接写入 [ModerationStore]（管理页的待处理举报会立即 +1）；
/// 正式应提交到服务端，由后端鉴权、去重并通知管理员。
library;

import 'package:flutter/material.dart';

import '../mock_data.dart';
import '../models.dart';
import '../moderation_store.dart';
import '../tokens.dart';
import '../widgets/list_action_target_card.dart';

class ListReportPage extends StatefulWidget {
  const ListReportPage({super.key, required this.list});

  final ShareList list;

  @override
  State<ListReportPage> createState() => _ListReportPageState();
}

class _ListReportPageState extends State<ListReportPage> {
  static const List<String> _presets = <String>[
    '内容与标签或说明不符',
    '疑似侵权、搬运或未经授权',
    '广告、引流或无关内容',
    '其他',
  ];

  final TextEditingController _reasonController = TextEditingController();
  String? _selectedPreset;
  bool _showError = false;

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  bool get _canSubmit => _reasonController.text.trim().isNotEmpty;

  void _selectPreset(String preset) {
    setState(() {
      final bool reselect = _selectedPreset == preset;
      _selectedPreset = reselect ? null : preset;
      if (reselect) {
        _reasonController.clear();
      } else {
        _reasonController.text = preset;
      }
      if (_canSubmit) _showError = false;
    });
  }

  void _submit() {
    final String reason = _reasonController.text.trim();
    if (reason.isEmpty) {
      setState(() => _showError = true);
      return;
    }
    ModerationStore.instance.addListReport(
      list: widget.list,
      reason: reason,
      reporterName: SharePlazaMock.currentUser.nickname,
    );
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey<String>('list-report-page'),
      backgroundColor: cs.surface,
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Column(
              children: <Widget>[
                ListActionTopBar(
                  title: '举报清单',
                  backKey: const ValueKey<String>('report-back'),
                  onBack: () => Navigator.of(context).maybePop(),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
                    children: <Widget>[
                      ListActionTargetCard(list: widget.list),
                      const SizedBox(height: 18),
                      Text(
                        '举报理由',
                        style: PlazaType.sectionTitle(context).copyWith(
                          fontSize: 16,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '必填 · 请写明具体问题，方便管理员核实。',
                        style: PlazaType.meta(context).copyWith(fontSize: 12),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: <Widget>[
                          for (int i = 0; i < _presets.length; i++)
                            ChoiceChip(
                              key: ValueKey<String>('report-reason-preset-$i'),
                              label: Text(_presets[i]),
                              selected: _selectedPreset == _presets[i],
                              onSelected: (_) => _selectPreset(_presets[i]),
                              labelStyle: PlazaType.tag(context).copyWith(
                                fontSize: 12,
                                color: _selectedPreset == _presets[i]
                                    ? cs.onSecondaryContainer
                                    : cs.onSurfaceVariant,
                              ),
                              selectedColor: cs.secondaryContainer,
                              backgroundColor: cs.surfaceContainerLow,
                              side: BorderSide(
                                color: cs.outlineVariant.withValues(alpha: 0.7),
                              ),
                              showCheckmark: false,
                              visualDensity: VisualDensity.compact,
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        key: const ValueKey<String>('report-reason-field'),
                        controller: _reasonController,
                        minLines: 4,
                        maxLines: 6,
                        maxLength: 200,
                        textInputAction: TextInputAction.newline,
                        onChanged: (_) => setState(() {
                          if (_selectedPreset != null &&
                              _reasonController.text != _selectedPreset) {
                            _selectedPreset = null;
                          }
                          if (_canSubmit) _showError = false;
                        }),
                        decoration: InputDecoration(
                          hintText: '例如：这份清单里混入了与标题不符的内容……',
                          errorText:
                              _showError && !_canSubmit ? '请填写举报理由' : null,
                          helperText: '请如实填写；同一份清单的举报会交给管理员核实。',
                          helperMaxLines: 3,
                          helperStyle:
                              PlazaType.meta(context).copyWith(fontSize: 11.5),
                          counterStyle:
                              PlazaType.meta(context).copyWith(fontSize: 10.5),
                        ),
                      ),
                    ],
                  ),
                ),
                ListActionSubmitBar(
                  label: '提交举报',
                  buttonKey: const ValueKey<String>('report-submit'),
                  onPressed: _submit,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
