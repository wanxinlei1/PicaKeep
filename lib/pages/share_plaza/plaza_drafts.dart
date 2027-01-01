import 'package:flutter/material.dart';
import 'plaza_api.dart';
import 'plaza_editor.dart';
import 'plaza_publish.dart';
import 'plaza_shared.dart';
import 'plaza_store.dart';

class PlazaDrafts extends StatefulWidget {
  const PlazaDrafts({super.key});
  @override
  State<PlazaDrafts> createState() => _DraftsState();
}

class _DraftsState extends State<PlazaDrafts> {
  final store = PlazaStore.instance;
  final selected = <String>{};
  bool busy = false;
  late Future<List<PlazaJson>> entries = store.drafts();
  void reload() {
    if (mounted) {
      setState(() {
        entries = store.drafts();
        selected.clear();
        busy = false;
      });
    }
  }

  Future<void> publish(List<PlazaJson> drafts) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await publishPlaza(context, [
        for (final d in drafts)
          if (selected.contains(d['localId'])) d
      ]);
    } catch (e) {
      if (mounted) plazaMessage(context, plazaFailure(e));
    } finally {
      reload();
    }
  }

  String status(PlazaJson d) {
    if (d['proposalId'] != null) return '已提交协作';
    if (d['remoteListId'] == null) return '本地草稿';
    try {
      if (snapshotHash(plazaSnapshot(d)) == d['lastPublishedHash']) {
        return '已发布 · v${d['remoteVersion']}';
      }
    } catch (_) {}
    return '待提交修改';
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<PlazaJson>>(
      future: entries,
      builder: (context, state) {
        final drafts = state.data ?? [];
        return Scaffold(
          appBar: AppBar(title: const Text('本地草稿'), actions: [
            if (selected.isNotEmpty)
              TextButton(
                  onPressed: busy ? null : () => publish(drafts),
                  child: Text('提交 ${selected.length} 份')),
          ]),
          floatingActionButton: FloatingActionButton.extended(
              heroTag: null,
              onPressed: busy
                  ? null
                  : () async {
                      await openPlazaEditor(context);
                      reload();
                    },
              icon: const Icon(Icons.add),
              label: const Text('新建清单')),
          body: state.hasError
              ? const Center(child: Text('无法读取草稿库'))
              : !state.hasData
                  ? const Center(child: CircularProgressIndicator())
                  : drafts.isEmpty
                      ? const Center(child: Text('还没有草稿。从收藏或下载页选择作品，也可在这里新建。'))
                      : AbsorbPointer(
                          absorbing: busy,
                          child: ListView.builder(
                              padding: const EdgeInsets.only(bottom: 100),
                              itemCount: drafts.length,
                              itemBuilder: (context, i) {
                                final d = drafts[i];
                                final id = d['localId'] as String;
                                return ListTile(
                                  leading: Checkbox(
                                      value: selected.contains(id),
                                      onChanged: (on) {
                                        if (on == true &&
                                            selected.length == 5) {
                                          plazaMessage(context, '每次最多提交 5 份');
                                          return;
                                        }
                                        setState(() {
                                          if (on == true) {
                                            selected.add(id);
                                          } else {
                                            selected.remove(id);
                                          }
                                        });
                                      }),
                                  title: Text(
                                      d['title'] == '' ? '未命名清单' : d['title']),
                                  subtitle: Text(
                                      '${plazaRows(d['items']).length} 部 · ${status(d)}'),
                                  onTap: () async {
                                    await openPlazaEditor(context, localId: id);
                                    reload();
                                  },
                                  trailing: IconButton(
                                      tooltip: '删除本地草稿',
                                      icon: const Icon(Icons.delete_outline),
                                      onPressed: () async {
                                        if (await plazaConfirm(
                                            context, '删除本地草稿？', '不影响已经发布的清单。',
                                            confirm: '删除')) {
                                          store.delete(id);
                                          reload();
                                        }
                                      }),
                                );
                              })),
        );
      });
}
