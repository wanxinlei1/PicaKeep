/// 广场设置页（从广场顶栏右侧齿轮进入）。
///
/// 只放真正影响广场浏览的设置，不放开发预览控件：
/// * 浏览内容：R18 内容开关（关闭后只构建全年龄档与全年龄 feed）；
/// * 卡片显示：作品标签行数，默认 2 行，可选 3 行 / 不限（完整标签始终可在
///   条目详情 sheet 里看全）；
/// * 关于：发布须知入口。
///
/// 预览控制（深色、加载/空/离线/错误状态等）仍在长按标题「广场」的浮层里。
library;

import 'package:flutter/material.dart';

import '../preview_controller.dart';
import '../tokens.dart';
import '../widgets/plaza_segmented_tabs.dart';
import '../widgets/publish_notes_sheet.dart';

Route<void> buildPlazaSettingsRoute(PreviewController controller) =>
    MaterialPageRoute<void>(
      builder: (BuildContext context) =>
          PlazaSettingsPage(controller: controller),
    );

class PlazaSettingsPage extends StatelessWidget {
  const PlazaSettingsPage({super.key, required this.controller});

  final PreviewController controller;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey<String>('plaza-settings-page'),
      backgroundColor: cs.surface,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 8, 0),
                  child: SizedBox(
                    height: 48,
                    child: Row(
                      children: <Widget>[
                        IconButton(
                          key: const ValueKey<String>('plaza-settings-back'),
                          tooltip: '返回',
                          onPressed: () => Navigator.of(context).maybePop(),
                          icon: Icon(
                            Icons.arrow_back_rounded,
                            color: cs.onSurface,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            '广场设置',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.pageTitle(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: AnimatedBuilder(
                    animation: controller,
                    builder: (BuildContext context, Widget? child) {
                      return ListView(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                        children: <Widget>[
                          _SettingsSection(
                            title: '浏览内容',
                            child: _SettingsSwitchRow(
                              key: const ValueKey<String>(
                                'settings-r18-row',
                              ),
                              switchKey: const ValueKey<String>(
                                'settings-r18-switch',
                              ),
                              title: '显示 R18 内容',
                              subtitle: controller.r18Enabled
                                  ? '已开启：广场会显示 R18 档，可在顶部切换全年龄 / R18。'
                                  : '已关闭：只显示全年龄内容，R18 档与入口都不会构建。',
                              value: controller.r18Enabled,
                              onChanged: controller.setR18Enabled,
                            ),
                          ),
                          const SizedBox(height: 14),
                          _SettingsSection(
                            title: '卡片显示',
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  '作品标签行数',
                                  style: PlazaType.itemTitle(context).copyWith(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  controller.workTagRows == 2
                                      ? '默认 2 行，超出不展示；点开条目可在详情里看全部标签。'
                                      : controller.workTagRows == 3
                                          ? '最多 3 行；超出不展示，完整标签可在条目详情里看。'
                                          : '不限行数，标签区会随内容变高；完整标签也可在条目详情里看。',
                                  style: PlazaType.bodySmall(
                                    context,
                                    color: cs.onSurfaceVariant,
                                  ).copyWith(fontSize: 12.5, height: 1.55),
                                ),
                                const SizedBox(height: 10),
                                PlazaSegmentedTabs<int>(
                                  segments: const <PlazaSegment<int>>[
                                    PlazaSegment<int>(
                                      value: 2,
                                      label: '2 行',
                                      key: ValueKey<String>(
                                        'settings-tag-rows-2',
                                      ),
                                    ),
                                    PlazaSegment<int>(
                                      value: 3,
                                      label: '3 行',
                                      key: ValueKey<String>(
                                        'settings-tag-rows-3',
                                      ),
                                    ),
                                    PlazaSegment<int>(
                                      value: 0,
                                      label: '不限',
                                      key: ValueKey<String>(
                                        'settings-tag-rows-unlimited',
                                      ),
                                    ),
                                  ],
                                  selected: controller.workTagRows,
                                  onChanged: controller.setWorkTagRows,
                                  semanticGroupLabel: '作品标签行数',
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),
                          _SettingsSection(
                            title: '关于',
                            child: InkWell(
                              key: const ValueKey<String>(
                                'settings-publish-notes',
                              ),
                              onTap: () => showPublishNotesSheet(context),
                              borderRadius: BorderRadius.circular(10),
                              child: ConstrainedBox(
                                constraints:
                                    const BoxConstraints(minHeight: 48),
                                child: Row(
                                  children: <Widget>[
                                    Icon(
                                      Icons.menu_book_outlined,
                                      size: 20,
                                      color: cs.primary,
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Text(
                                        '发布须知',
                                        style: PlazaType.body(
                                          context,
                                          color: cs.onSurface,
                                        ).copyWith(fontSize: 14),
                                      ),
                                    ),
                                    Icon(
                                      Icons.chevron_right_rounded,
                                      size: 20,
                                      color: cs.onSurfaceVariant.withValues(
                                        alpha: 0.7,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SettingsSection extends StatelessWidget {
  const _SettingsSection({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 8),
          child: Row(
            children: <Widget>[
              Container(
                width: 3,
                height: 14,
                decoration: BoxDecoration(
                  color: cs.primary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 7),
              Text(
                title,
                style: PlazaType.sectionTitle(context).copyWith(fontSize: 15),
              ),
            ],
          ),
        ),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: child,
        ),
      ],
    );
  }
}

class _SettingsSwitchRow extends StatelessWidget {
  const _SettingsSwitchRow({
    super.key,
    required this.switchKey,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final Key switchKey;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Row(
      children: <Widget>[
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                title,
                style: PlazaType.itemTitle(context).copyWith(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                subtitle,
                style: PlazaType.bodySmall(
                  context,
                  color: cs.onSurfaceVariant,
                ).copyWith(fontSize: 12, height: 1.5),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Switch(
          key: switchKey,
          value: value,
          onChanged: onChanged,
        ),
      ],
    );
  }
}
