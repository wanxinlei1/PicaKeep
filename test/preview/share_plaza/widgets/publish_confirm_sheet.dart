/// 分享清单编辑/草稿页 · 发布确认 sheet。
///
/// 一次发布走完四个阶段：确认 → 提交中 → 成功 / 失败。确认态把「发出去会变成
/// 什么样」说清楚：标题、类型预告（全年龄 / 部分可见 / 仅 R18 档可见）、两档
/// 可见数、发布时间、公开范围与今日额度；提交中按钮 loading 且重复点击无效；
/// 成功展示已发布反馈与剩余额度；失败保留草稿与额度，可重试或返回修改。
/// 全部是本地模拟（onSubmit 由页面提供，延迟与额度都由本地状态扮演），不联网。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';
import 'editor_models.dart';

/// 提交动作：由编辑器页面提供，返回 true 表示发布成功（额度已在页面里扣除）。
/// 参数 simulateFailure 为 true 时模拟网络失败，不扣额度。
typedef EditorPublishSubmit = Future<bool> Function({
  required bool simulateFailure,
});

/// 发布确认要展示的一份快照（页面在打开 sheet 时算好，sheet 不再读页面状态）。
@immutable
class PublishConfirmRequest {
  const PublishConfirmRequest({
    required this.title,
    required this.visibility,
    required this.remainingQuota,
    this.isUpdate = false,
    this.publishTimeLabel = '立即发布',
  });

  final String title;
  final EditorVisibility visibility;

  /// 打开确认时今日剩余额度（含本次）。
  final int remainingQuota;

  /// 本次是更新已发布清单（文案用「更新」）还是首次发布。
  final bool isUpdate;

  /// 发布时间预告。本地设计稿固定「立即发布」。
  final String publishTimeLabel;
}

/// sheet 关闭时的结果：页面据此决定是否跟着返回、是否提示「发布未完成」。
@immutable
class PublishSheetOutcome {
  const PublishSheetOutcome({
    required this.published,
    this.requestReturn = false,
    this.failed = false,
  });

  final bool published;

  /// 成功态点了「完成并返回」：页面应跟着 pop。
  final bool requestReturn;

  /// 失败态点了「返回修改」：页面应提示草稿仍在本机。
  final bool failed;
}

Future<PublishSheetOutcome?> showPublishConfirmSheet(
  BuildContext context, {
  required PublishConfirmRequest request,
  required EditorPublishSubmit onSubmit,
}) {
  final ColorScheme cs = Theme.of(context).colorScheme;
  return showModalBottomSheet<PublishSheetOutcome>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    // 确认发布是要消耗额度的动作：不允许误触遮罩 / 下滑关闭；显式「返回修改」
    // 或关闭才算取消。提交中连关闭与系统返回都禁用（PopScope）。
    isDismissible: false,
    enableDrag: false,
    backgroundColor: cs.surfaceContainerLow,
    barrierColor: cs.scrim.withValues(alpha: 0.42),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(PlazaRadius.sheet),
      ),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (BuildContext context) =>
        PublishConfirmSheet(request: request, onSubmit: onSubmit),
  );
}

enum _PublishPhase { confirm, submitting, success, failure }

class PublishConfirmSheet extends StatefulWidget {
  const PublishConfirmSheet({
    super.key,
    required this.request,
    required this.onSubmit,
  });

  final PublishConfirmRequest request;
  final EditorPublishSubmit onSubmit;

  @override
  State<PublishConfirmSheet> createState() => _PublishConfirmSheetState();
}

class _PublishConfirmSheetState extends State<PublishConfirmSheet> {
  _PublishPhase _phase = _PublishPhase.confirm;

  bool get _busy => _phase == _PublishPhase.submitting;
  bool get _isUpdate => widget.request.isUpdate;

  /// 成功后展示的剩余额度（页面已扣掉 1 次）。
  int get _remainingAfter {
    final int remaining = widget.request.remainingQuota;
    return remaining > 0 ? remaining - 1 : 0;
  }

  Future<void> _submit({bool simulateFailure = false}) async {
    // 防重复：提交中 / 已成功都不再发起；页面侧 onSubmit 另有 _publishing 守卫。
    if (_phase == _PublishPhase.submitting || _phase == _PublishPhase.success) {
      return;
    }
    setState(() => _phase = _PublishPhase.submitting);
    bool ok = false;
    try {
      ok = await widget.onSubmit(simulateFailure: simulateFailure);
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    setState(() => _phase = ok ? _PublishPhase.success : _PublishPhase.failure);
  }

  void _handleBackEdit() {
    if (_busy) return;
    Navigator.of(context).pop(
      PublishSheetOutcome(
        published: false,
        failed: _phase == _PublishPhase.failure,
      ),
    );
  }

  void _handleClose() {
    if (_busy) return;
    switch (_phase) {
      case _PublishPhase.confirm:
        Navigator.of(context).pop(const PublishSheetOutcome(published: false));
      case _PublishPhase.failure:
        Navigator.of(context).pop(
          const PublishSheetOutcome(published: false, failed: true),
        );
      case _PublishPhase.success:
        Navigator.of(context).pop(const PublishSheetOutcome(published: true));
      case _PublishPhase.submitting:
        break;
    }
  }

  void _handleSuccessStay() {
    Navigator.of(context).pop(const PublishSheetOutcome(published: true));
  }

  void _handleSuccessReturn() {
    Navigator.of(context).pop(
      const PublishSheetOutcome(published: true, requestReturn: true),
    );
  }

  String get _headerTitle {
    switch (_phase) {
      case _PublishPhase.confirm:
      case _PublishPhase.submitting:
        return _isUpdate ? '确认更新' : '确认发布';
      case _PublishPhase.success:
        return _isUpdate ? '更新完成' : '发布完成';
      case _PublishPhase.failure:
        return '发布未完成';
    }
  }

  String get _confirmSubtitle => _isUpdate
      ? '确认后会更新广场上这份清单的已发布版本，并消耗 1 次额度。'
      : '确认后会立即出现在对应档位。发布前，所有内容只留在本机。';

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return PopScope(
      canPop: !_busy,
      child: SafeArea(
        top: false,
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: SingleChildScrollView(
              key: const ValueKey<String>('publish-confirm-sheet'),
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: cs.outlineVariant,
                        borderRadius: BorderRadius.circular(PlazaRadius.pill),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          _headerTitle,
                          key: const ValueKey<String>('publish-sheet-title'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: PlazaType.screenTitle(context),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey<String>('publish-close'),
                        onPressed: _busy ? null : _handleClose,
                        tooltip: '关闭发布确认',
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                  if (_phase == _PublishPhase.confirm ||
                      _phase == _PublishPhase.submitting) ...<Widget>[
                    Text(
                      _confirmSubtitle,
                      style: PlazaType.bodySmall(context).copyWith(
                        fontSize: 12.5,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 10),
                    _buildConfirmBody(context),
                    const SizedBox(height: 12),
                    _buildConfirmFooter(context),
                  ] else if (_phase == _PublishPhase.success) ...<Widget>[
                    _buildSuccessBody(context),
                  ] else ...<Widget>[
                    _buildFailureBody(context),
                  ],
                  const SizedBox(height: 6),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildConfirmBody(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final PublishConfirmRequest request = widget.request;
    final EditorVisibility visibility = request.visibility;
    final ShareListType type = visibility.resolvedType;

    final Color tint;
    final Color onTint;
    final IconData typeIcon;
    switch (type) {
      case ShareListType.allAges:
        tint = cs.secondaryContainer;
        onTint = cs.onSecondaryContainer;
        typeIcon = Icons.public_rounded;
      case ShareListType.mixed:
        tint = cs.tertiaryContainer;
        onTint = cs.onTertiaryContainer;
        typeIcon = Icons.filter_alt_outlined;
      case ShareListType.matureOnly:
        tint = cs.errorContainer;
        onTint = cs.onErrorContainer;
        typeIcon = Icons.lock_outline_rounded;
      case ShareListType.hidden:
        tint = cs.errorContainer;
        onTint = cs.onErrorContainer;
        typeIcon = Icons.visibility_off_outlined;
    }

    final bool lowQuota = request.remainingQuota <= 1;
    final Color quotaBackground =
        lowQuota ? cs.tertiaryContainer : cs.surfaceContainerHighest;
    final Color quotaForeground =
        lowQuota ? cs.onTertiaryContainer : cs.onSurface;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // ── 标题 ───────────────────────────────────────────────────────
        Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                _isUpdate ? '即将更新' : '即将发布',
                style: PlazaType.meta(
                  context,
                  color: cs.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ).copyWith(fontSize: 11),
              ),
              const SizedBox(height: 4),
              Text(
                request.title,
                key: const ValueKey<String>('publish-list-title'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.cardTitle(context).copyWith(fontSize: 17.5),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // ── 类型预告 ───────────────────────────────────────────────────
        Container(
          key: const ValueKey<String>('publish-type-card'),
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: tint,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(typeIcon, size: 18, color: onTint),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '发布后的类型预告',
                      style: PlazaType.meta(
                        context,
                        color: onTint,
                        fontWeight: FontWeight.w600,
                      ).copyWith(fontSize: 11),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      visibility.typeTitle,
                      key: const ValueKey<String>('publish-type-title'),
                      style: PlazaType.body(context, color: onTint).copyWith(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      visibility.typeDescription,
                      key: const ValueKey<String>('publish-type-description'),
                      style: PlazaType.bodySmall(context, color: onTint)
                          .copyWith(fontSize: 12, height: 1.5),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // ── 两档可见数 + 发布时间 ─────────────────────────────────────
        Container(
          padding: const EdgeInsets.only(top: 10, bottom: 4),
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: _PublishMetric(
                        label: '全年龄档可见',
                        value: '${visibility.allAgesVisibleCount} 条',
                        valueKey: const ValueKey<String>(
                          'publish-all-ages-visible',
                        ),
                      ),
                    ),
                    Container(
                      width: 1,
                      height: 34,
                      color: cs.outlineVariant,
                    ),
                    Expanded(
                      child: _PublishMetric(
                        label: 'R18 档可见',
                        value: '${visibility.r18VisibleCount} 条',
                        valueKey: const ValueKey<String>('publish-r18-visible'),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Divider(
                height: 1,
                color: cs.outlineVariant.withValues(alpha: 0.7),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.schedule_rounded,
                      size: 15,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '发布时间',
                      style: PlazaType.meta(context).copyWith(fontSize: 12),
                    ),
                    const Spacer(),
                    Text(
                      request.publishTimeLabel,
                      key: const ValueKey<String>('publish-time'),
                      maxLines: 1,
                      style: PlazaType.meta(
                        context,
                        color: cs.onSurface,
                        fontWeight: FontWeight.w600,
                      ).copyWith(fontSize: 12.5),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // ── 公开范围提醒 ───────────────────────────────────────────────
        Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(
                    Icons.visibility_outlined,
                    size: 15,
                    color: cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '公开范围',
                    style: PlazaType.meta(
                      context,
                      color: cs.onSurface,
                      fontWeight: FontWeight.w600,
                    ).copyWith(fontSize: 12),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              for (final String line in editorScopeReminders(type))
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Container(
                          width: 4,
                          height: 4,
                          decoration: BoxDecoration(
                            color: cs.onSurfaceVariant,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          line,
                          style: PlazaType.bodySmall(
                            context,
                            color: cs.onSurface,
                          ).copyWith(fontSize: 12, height: 1.45),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 10),

// ── 今日额度 ───────────────────────────────────────────────────
        Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: quotaBackground,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(
                    Icons.local_activity_outlined,
                    size: 16,
                    color: quotaForeground,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '今日剩余 ${request.remainingQuota} / '
                      '$editorDailyPublishQuota 次',
                      key: const ValueKey<String>('publish-quota-text'),
                      style: PlazaType.body(
                        context,
                        color: quotaForeground,
                      ).copyWith(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        height: 1.4,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '本次消耗 1 次',
                    style: PlazaType.meta(
                      context,
                      color: quotaForeground,
                      fontWeight: FontWeight.w600,
                    ).copyWith(fontSize: 11.5),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                '发布与更新共用，本地草稿不占额度。',
                style: PlazaType.bodySmall(
                  context,
                  color: quotaForeground,
                ).copyWith(fontSize: 11.5, height: 1.45),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildConfirmFooter(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            OutlinedButton(
              key: const ValueKey<String>('publish-back-edit'),
              onPressed: _busy ? null : _handleBackEdit,
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(104, 52),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(PlazaRadius.field),
                ),
                side: BorderSide(color: cs.outlineVariant),
              ),
              child: const Text('返回修改'),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton(
                key: const ValueKey<String>('publish-submit'),
                onPressed: _busy ? null : () => _submit(),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: _busy
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              // 禁用态按钮的底色是浅灰，进度环用次要字色才看得见。
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              _isUpdate ? '正在更新…' : '正在发布…',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      )
                    : Text(
                        _isUpdate ? '更新到广场' : '发布到广场',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
            ),
          ],
        ),
        if (!_busy) ...<Widget>[
          const SizedBox(height: 2),
          Center(
            child: TextButton.icon(
              key: const ValueKey<String>('publish-simulate-failure'),
              onPressed: () => _submit(simulateFailure: true),
              icon: const Icon(Icons.wifi_off_rounded, size: 15),
              label: const Text('模拟一次发布失败（预览）'),
              style: TextButton.styleFrom(
                foregroundColor: cs.onSurfaceVariant,
                minimumSize: const Size(48, 48),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                textStyle: PlazaType.meta(
                  context,
                  color: cs.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ).copyWith(fontSize: 11.5),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSuccessBody(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final PublishConfirmRequest request = widget.request;
    final Color onTint = cs.onPrimaryContainer;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const SizedBox(height: 8),
        Center(
          child: Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.check_rounded,
              size: 30,
              color: cs.onPrimaryContainer,
            ),
          ),
        ),
        const SizedBox(height: 12),
        Text(
          _isUpdate ? '已更新到广场' : '已发布到广场',
          key: const ValueKey<String>('publish-success-title'),
          textAlign: TextAlign.center,
          style: PlazaType.screenTitle(context),
        ),
        const SizedBox(height: 6),
        Text(
          request.title,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: PlazaType.itemTitle(context).copyWith(fontSize: 14.5),
        ),
        const SizedBox(height: 6),
        Text(
          request.visibility.publishedLine,
          textAlign: TextAlign.center,
          style: PlazaType.bodySmall(context).copyWith(
            fontSize: 12.5,
            height: 1.5,
          ),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: cs.primaryContainer,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            children: <Widget>[
              Text(
                '今日剩余 $_remainingAfter / $editorDailyPublishQuota 次',
                key: const ValueKey<String>('publish-quota-text'),
                textAlign: TextAlign.center,
                style: PlazaType.body(context, color: onTint).copyWith(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '草稿已同步为已发布版本。',
                textAlign: TextAlign.center,
                style: PlazaType.bodySmall(
                  context,
                  color: onTint,
                ).copyWith(fontSize: 11.5, height: 1.45),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        FilledButton(
          key: const ValueKey<String>('publish-success-return'),
          onPressed: _handleSuccessReturn,
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(52),
            padding: const EdgeInsets.symmetric(horizontal: 16),
          ),
          child: const Text('完成并返回'),
        ),
        const SizedBox(height: 6),
        TextButton(
          key: const ValueKey<String>('publish-success-stay'),
          onPressed: _handleSuccessStay,
          style: TextButton.styleFrom(
            minimumSize: const Size.fromHeight(48),
            foregroundColor: cs.onSurfaceVariant,
            textStyle: PlazaType.action(
              context,
              color: cs.onSurfaceVariant,
            ).copyWith(fontSize: 13.5),
          ),
          child: const Text('继续编辑'),
        ),
      ],
    );
  }

  Widget _buildFailureBody(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const SizedBox(height: 8),
        Center(
          child: Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: cs.errorContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.cloud_off_outlined,
              size: 28,
              color: cs.onErrorContainer,
            ),
          ),
        ),
        const SizedBox(height: 12),
        Text(
          '发布没有完成',
          key: const ValueKey<String>('publish-failure-title'),
          textAlign: TextAlign.center,
          style: PlazaType.screenTitle(context),
        ),
        const SizedBox(height: 6),
        Text(
          '别担心，草稿还在本机，发布额度也没有被扣除。\n'
          '检查一下网络，再试一次；或者先回去改一改。',
          textAlign: TextAlign.center,
          style: PlazaType.body(
            context,
            color: cs.onSurfaceVariant,
          ).copyWith(fontSize: 13, height: 1.65),
        ),
        const SizedBox(height: 10),
        Center(
          child: Text(
            '当前剩余额度 ${widget.request.remainingQuota} / '
            '$editorDailyPublishQuota 次',
            style: PlazaType.meta(context).copyWith(fontSize: 12),
          ),
        ),
        const SizedBox(height: 14),
        Row(
          children: <Widget>[
            OutlinedButton(
              key: const ValueKey<String>('publish-back-edit'),
              onPressed: _busy ? null : _handleBackEdit,
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(104, 52),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(PlazaRadius.field),
                ),
                side: BorderSide(color: cs.outlineVariant),
              ),
              child: const Text('返回修改'),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton(
                key: const ValueKey<String>('publish-retry'),
                onPressed: _busy ? null : () => _submit(),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: Text(
                  _isUpdate ? '重试更新' : '重试发布',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// 两档可见数里的一格：大数字 + 小标签。
class _PublishMetric extends StatelessWidget {
  const _PublishMetric({
    required this.label,
    required this.value,
    required this.valueKey,
  });

  final String label;
  final String value;
  final Key valueKey;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(left: 2),
          child: Text(
            value,
            key: valueKey,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.body(context, color: cs.onSurface).copyWith(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              height: 1.3,
            ),
          ),
        ),
        const SizedBox(height: 1),
        Padding(
          padding: const EdgeInsets.only(left: 2),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.meta(context).copyWith(fontSize: 11.5),
          ),
        ),
      ],
    );
  }
}
