import 'package:flutter/material.dart';
import 'plaza_editor.dart' show openPlazaEditor;
import 'plaza_store.dart';

/// 只在明确按下「下一步」时返回。null 代表新草稿，弹层本身返回 null 代表取消。
class PlazaDraftChoice {
  const PlazaDraftChoice(this.localId);
  final String? localId;
}

/// 每次打开选择器使用一个独立实例，切换到分享档才读取草稿。左侧收藏流程
/// 不需要初始化广场数据库，取消、返回、切档均不创建或修改清单。
class PlazaDestination {
  PlazaDestination(Iterable<PlazaJson> items,
      {PlazaStore? store, this.onConfirm})
      : entries = List.unmodifiable(items),
        _store = store ?? PlazaStore.instance;

  final List<PlazaJson> entries;
  final PlazaStore _store;
  final Future<void> Function(BuildContext, String?, List<PlazaJson>)?
      onConfirm;
  late final Future<List<PlazaJson>> _drafts = _store.drafts();
  bool _confirmed = false;
  bool get confirmed => _confirmed;

  Future<void> edit(BuildContext context, PlazaDraftChoice choice) async {
    _confirmed = true;
    if (!context.mounted) return;
    final handler = onConfirm;
    if (handler != null) {
      await handler(context, choice.localId, entries);
    } else {
      await openPlazaEditor(context,
          localId: choice.localId, additions: entries);
    }
  }
}

/// 本地收藏夹的「更多操作」直接选择草稿，不展示复制/移动收藏夹的控件。
Future<void> showPlazaDraftPicker(
    BuildContext context, PlazaDestination destination) async {
  String? selectedId;
  final choice = await showModalBottomSheet<PlazaDraftChoice>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => DraggableScrollableSheet(
      initialChildSize: .62,
      expand: false,
      builder: (context, controller) =>
          StatefulBuilder(builder: (context, update) {
        return Column(children: [
          Text('分享到广场', style: Theme.of(context).textTheme.titleMedium),
          Expanded(
              child: PlazaDraftPicker(
            destination: destination,
            controller: controller,
            selectedId: selectedId,
            onSelected: (id) => update(() => selectedId = id),
          )),
        ]);
      }),
    ),
  );
  if (context.mounted && choice != null) {
    await destination.edit(context, choice);
  }
}

class PlazaDraftPicker extends StatelessWidget {
  const PlazaDraftPicker({
    super.key,
    required this.destination,
    required this.controller,
    required this.selectedId,
    required this.onSelected,
  });

  final PlazaDestination destination;
  final ScrollController controller;
  final String? selectedId;
  final ValueChanged<String?> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final entries = destination.entries;
    final offline = entries.where((item) => !hasOnlineIdentity(item)).length;
    return FutureBuilder<List<PlazaJson>>(
      future: destination._drafts,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return const Center(child: Text('读取本地草稿失败，请关闭后重试'));
        }
        final drafts = snapshot.data;
        if (drafts == null) {
          return const Center(child: CircularProgressIndicator());
        }
        final selected =
            drafts.where((e) => e['localId'] == selectedId).firstOrNull;
        String? error;
        try {
          // 预检用副本，不能在用户确认前改写原草稿的 items。
          final draftCopy = <String, dynamic>{
            'items': [
              for (final item in plazaRows(selected?['items'])) {...item}
            ]
          };
          addPlazaEntries(draftCopy, entries);
        } on FormatException catch (e) {
          error = e.message;
        }
        Widget row(String? id, String title, String subtitle) {
          final picked = selectedId == id;
          return Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: ListTile(
              key: ValueKey('plaza-destination-$id'),
              selected: picked,
              selectedTileColor: theme.colorScheme.primaryContainer,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16)),
              leading: Icon(id == null ? Icons.add : Icons.edit_note),
              title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(subtitle),
              trailing:
                  Icon(picked ? Icons.check_circle : Icons.circle_outlined),
              onTap: () => onSelected(id),
            ),
          );
        }

        return Column(children: [
          Expanded(
              child: ListView(
            controller: controller,
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            children: [
              Text('已选择 ${entries.length} 部作品，下一步只保存到本机。',
                  style: theme.textTheme.bodySmall),
              if (offline > 0)
                Text('其中 $offline 部缺少在线来源，只能留在本地草稿，发布前需移除。',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.error)),
              const SizedBox(height: 12),
              row(null, '新建清单草稿', '每份清单最多 100 部作品'),
              for (final draft in drafts)
                row(
                    draft['localId'] as String,
                    (draft['title'] as String? ?? '').trim().isEmpty
                        ? '未命名清单'
                        : draft['title'],
                    '${plazaRows(draft['items']).length} 部作品'),
            ],
          )),
          if (error != null)
            Text(error,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.error)),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: FilledButton(
                    onPressed: error == null && entries.isNotEmpty
                        ? () {
                            if (ModalRoute.of(context)?.isCurrent != true) {
                              return;
                            }
                            Navigator.pop(
                                context, PlazaDraftChoice(selectedId));
                          }
                        : null,
                    child: const Text('下一步：编辑清单'),
                  )),
            ),
          ),
        ]);
      },
    );
  }
}
