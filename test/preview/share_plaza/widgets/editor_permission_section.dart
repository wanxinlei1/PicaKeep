/// 分享清单编辑/草稿页 · 「清单权限」区块。
///
/// 与上一块「内容分级」同款：复用 [PlazaSegmentedTabs] 做 `公共 | 半公共 | 仅自己`
/// 三档；下方只跟一行当前权限说明。权限只影响其他人对清单的编辑 / 添加行为，
/// 不影响内容分级与可见范围。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';
import 'editor_style.dart';
import 'plaza_segmented_tabs.dart';

class EditorPermissionSection extends StatelessWidget {
  const EditorPermissionSection({
    super.key,
    required this.permission,
    required this.onChanged,
  });

  final ShareListPermission permission;
  final ValueChanged<ShareListPermission> onChanged;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const EditorSectionHeader(
          title: '清单权限',
          trailing: '决定谁可以编辑和添加',
        ),
        const SizedBox(height: 10),
        Container(
          key: const ValueKey<String>('editor-permission-section'),
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(PlazaRadius.card),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 268),
                child: SizedBox(
                  width: double.infinity,
                  child: PlazaSegmentedTabs<ShareListPermission>(
                    segments: const <PlazaSegment<ShareListPermission>>[
                      PlazaSegment<ShareListPermission>(
                        value: ShareListPermission.public,
                        label: '公共',
                        key: ValueKey<String>('editor-permission-public'),
                      ),
                      PlazaSegment<ShareListPermission>(
                        value: ShareListPermission.semiPublic,
                        label: '半公共',
                        key: ValueKey<String>('editor-permission-semi-public'),
                      ),
                      PlazaSegment<ShareListPermission>(
                        value: ShareListPermission.private,
                        label: '仅自己',
                        key: ValueKey<String>('editor-permission-private'),
                      ),
                    ],
                    selected: permission,
                    onChanged: onChanged,
                    semanticGroupLabel: '清单权限',
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                permission.helper,
                key: const ValueKey<String>('editor-permission-helper'),
                style: PlazaType.bodySmall(context).copyWith(
                  fontSize: 12.5,
                  height: 1.55,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
