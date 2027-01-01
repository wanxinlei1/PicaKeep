/// 管理员「整改清单」页：从清单详情顶栏的「整改」进入，仅管理员可操作。
///
/// 可做：要求整改 / 设为不显示 / 恢复显示；调整置顶、推荐（仅管理员）；
/// 所有提交都必须填写理由。预览直接写 [ModerationStore]，正式由后端落库、
/// 校验管理员角色并向作者发通知。
library;

import 'package:flutter/material.dart';

import '../mock_data.dart';
import '../models.dart';
import '../moderation_store.dart';
import '../tokens.dart';
import '../widgets/list_action_target_card.dart';

class ListRectifyPage extends StatefulWidget {
  const ListRectifyPage({super.key, required this.list});

  final ShareList list;

  @override
  State<ListRectifyPage> createState() => _ListRectifyPageState();
}

class _ListRectifyPageState extends State<ListRectifyPage> {
  final TextEditingController _reasonController = TextEditingController();
  late ListRectificationAction _action;
  late bool _pinned;
  late bool _recommended;
  late bool _hidden;
  bool _showError = false;

  ModerationStore get _store => ModerationStore.instance;

  @override
  void initState() {
    super.initState();
    _hidden = _store.isListRemoved(widget.list.id);
    _action = _hidden
        ? ListRectificationAction.restore
        : ListRectificationAction.requestFix;
    _pinned = _store.isListPinned(widget.list.id);
    _recommended = _store.isListRecommended(widget.list.id);
  }

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  List<ListRectificationAction> get _availableActions =>
      <ListRectificationAction>[
        ListRectificationAction.requestFix,
        if (_hidden)
          ListRectificationAction.restore
        else
          ListRectificationAction.hide,
      ];

  String get _submitLabel => switch (_action) {
        ListRectificationAction.requestFix => '发出整改通知',
        ListRectificationAction.hide => '确认设为不显示',
        ListRectificationAction.restore => '确认恢复显示',
      };

  void _submit() {
    if (!SharePlazaMock.currentUser.isAdmin) return;
    final String reason = _reasonController.text.trim();
    if (reason.isEmpty) {
      setState(() => _showError = true);
      return;
    }
    _store.applyRectification(
      widget.list,
      action: _action,
      reason: reason,
      pinned: _pinned,
      recommended: _recommended,
    );
    final String message = switch (_action) {
      ListRectificationAction.requestFix => '已向作者发出整改通知',
      ListRectificationAction.hide => '已设为不显示，并记录处理理由',
      ListRectificationAction.restore => '已恢复显示',
    };
    Navigator.of(context).pop(message);
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    if (!SharePlazaMock.currentUser.isAdmin) {
      return Scaffold(
        backgroundColor: cs.surface,
        body: const SafeArea(
          child: Center(
            child: Text('仅管理员可以打开整改页'),
          ),
        ),
      );
    }
    return Scaffold(
      key: const ValueKey<String>('list-rectify-page'),
      backgroundColor: cs.surface,
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Column(
              children: <Widget>[
                ListActionTopBar(
                  title: '整改清单',
                  backKey: const ValueKey<String>('rectify-back'),
                  onBack: () => Navigator.of(context).maybePop(),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
                    children: <Widget>[
                      ListActionTargetCard(list: widget.list),
                      if (_hidden) ...<Widget>[
                        const SizedBox(height: 10),
                        Container(
                          key: const ValueKey<String>(
                            'rectify-hidden-hint',
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 9,
                          ),
                          decoration: BoxDecoration(
                            color: cs.errorContainer.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            '这份清单目前不显示在广场。你可以恢复显示。',
                            style: PlazaType.meta(context,
                                    color: cs.onErrorContainer)
                                .copyWith(fontSize: 12),
                          ),
                        ),
                      ],
                      const SizedBox(height: 18),
                      _sectionTitle(context, '处理方式'),
                      const SizedBox(height: 8),
                      for (final ListRectificationAction action
                          in _availableActions)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: _RectifyActionOption(
                            action: action,
                            selected: _action == action,
                            onTap: () => setState(() => _action = action),
                          ),
                        ),
                      const SizedBox(height: 10),
                      _sectionTitle(context, '展示设置'),
                      const SizedBox(height: 2),
                      Text(
                        '仅管理员可调整。',
                        style: PlazaType.meta(context).copyWith(fontSize: 11.5),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: cs.outlineVariant.withValues(alpha: 0.7),
                            width: 0.7,
                          ),
                        ),
                        child: Column(
                          children: <Widget>[
                            SwitchListTile(
                              key: const ValueKey<String>(
                                'rectify-pin-switch',
                              ),
                              value: _pinned,
                              onChanged: (bool value) =>
                                  setState(() => _pinned = value),
                              title: Text(
                                '置顶',
                                style: PlazaType.itemTitle(context)
                                    .copyWith(fontSize: 14),
                              ),
                              subtitle: Text(
                                '排在广场列表前部，并带「置顶」标识',
                                style: PlazaType.meta(context)
                                    .copyWith(fontSize: 11.5),
                              ),
                              dense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                            ),
                            Divider(
                              height: 1,
                              indent: 12,
                              endIndent: 12,
                              color: cs.outlineVariant.withValues(alpha: 0.5),
                            ),
                            SwitchListTile(
                              key: const ValueKey<String>(
                                'rectify-recommend-switch',
                              ),
                              value: _recommended,
                              onChanged: (bool value) =>
                                  setState(() => _recommended = value),
                              title: Text(
                                '推荐',
                                style: PlazaType.itemTitle(context)
                                    .copyWith(fontSize: 14),
                              ),
                              subtitle: Text(
                                '排在推荐位，并带「推荐」标识',
                                style: PlazaType.meta(context)
                                    .copyWith(fontSize: 11.5),
                              ),
                              dense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 18),
                      _sectionTitle(context, '整改理由'),
                      const SizedBox(height: 4),
                      Text(
                        '必填 · 作者会收到这条理由。',
                        style: PlazaType.meta(context).copyWith(fontSize: 12),
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        key: const ValueKey<String>('rectify-reason-field'),
                        controller: _reasonController,
                        minLines: 4,
                        maxLines: 6,
                        maxLength: 200,
                        textInputAction: TextInputAction.newline,
                        onChanged: (_) {
                          if (_showError &&
                              _reasonController.text.trim().isNotEmpty) {
                            setState(() => _showError = false);
                          }
                        },
                        decoration: InputDecoration(
                          hintText: '请写明整改原因或处理依据……',
                          errorText: _showError &&
                                  _reasonController.text.trim().isEmpty
                              ? '请填写整改理由'
                              : null,
                          counterStyle:
                              PlazaType.meta(context).copyWith(fontSize: 10.5),
                        ),
                      ),
                    ],
                  ),
                ),
                ListActionSubmitBar(
                  label: _submitLabel,
                  buttonKey: const ValueKey<String>('rectify-submit'),
                  onPressed: _submit,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _sectionTitle(BuildContext context, String text) {
    return Text(
      text,
      style: PlazaType.sectionTitle(context).copyWith(fontSize: 16),
    );
  }
}

class _RectifyActionOption extends StatelessWidget {
  const _RectifyActionOption({
    required this.action,
    required this.selected,
    required this.onTap,
  });

  final ListRectificationAction action;
  final bool selected;
  final VoidCallback onTap;

  String get _keyName => switch (action) {
        ListRectificationAction.requestFix => 'request',
        ListRectificationAction.hide => 'hide',
        ListRectificationAction.restore => 'restore',
      };

  String get _title => switch (action) {
        ListRectificationAction.requestFix => '要求整改',
        ListRectificationAction.hide => '不显示',
        ListRectificationAction.restore => '恢复显示',
      };

  String get _subtitle => switch (action) {
        ListRectificationAction.requestFix => '向作者发出整改通知，清单保持当前展示状态',
        ListRectificationAction.hide => '从广场隐藏这份清单，并通知作者',
        ListRectificationAction.restore => '把这份清单重新放回广场',
      };

  IconData get _icon => switch (action) {
        ListRectificationAction.requestFix => Icons.edit_note_rounded,
        ListRectificationAction.hide => Icons.visibility_off_outlined,
        ListRectificationAction.restore => Icons.visibility_outlined,
      };

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Material(
      color: selected ? cs.secondaryContainer : cs.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: selected
              ? cs.secondary
              : cs.outlineVariant.withValues(alpha: 0.7),
          width: selected ? 1.2 : 0.7,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey<String>('rectify-action-$_keyName'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          child: Row(
            children: <Widget>[
              Icon(
                selected
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_unchecked_rounded,
                size: 20,
                color: selected ? cs.primary : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Icon(
                _icon,
                size: 18,
                color: selected ? cs.onSecondaryContainer : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      _title,
                      style: PlazaType.itemTitle(context).copyWith(
                        fontSize: 14,
                        color:
                            selected ? cs.onSecondaryContainer : cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _subtitle,
                      style: PlazaType.meta(context).copyWith(
                        fontSize: 11.5,
                        color: selected
                            ? cs.onSecondaryContainer
                            : cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
