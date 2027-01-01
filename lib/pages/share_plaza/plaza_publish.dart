import 'package:flutter/material.dart';
import 'plaza_account.dart';
import 'plaza_api.dart';
import 'plaza_shared.dart';
import 'plaza_store.dart';

/// 同一批草稿、相同快照重试沿用提交键。编辑后生成新键，更新必须带服务器版本。
Future<bool> publishPlaza(BuildContext context, List<PlazaJson> drafts) async {
  final api = PlazaApi.instance;
  final store = PlazaStore.instance;
  if (drafts.isEmpty || drafts.length > 5) {
    throw const FormatException('一次可提交 1 至 5 份清单');
  }
  // 草稿保存后更新时间会改变列表次序，重试仍要按同一顺序计算提交键。
  drafts = List.of(drafts)
    ..sort((a, b) => (a['localId'] as String).compareTo(b['localId']));
  final batch = drafts.length > 1;
  final payloads = <PlazaJson>[];
  for (final d in drafts) {
    if (d['remoteEndpoint'] != null && d['remoteEndpoint'] != api.endpoint) {
      throw const FormatException('该清单属于另一服务，请先切回原地址');
    }
    payloads.add({
      ...plazaSnapshot(d),
      if (d['remoteListId'] != null) ...{
        if (batch) 'id': d['remoteListId'],
        'expectedVersion': d['remoteVersion'],
      },
    });
  }
  if (!api.signedIn) await showPlazaAccount(context);
  if (!context.mounted || !api.signedIn) return false;
  final origin = api.endpoint;
  final account = api.user!['id'];
  var cost = 0;
  for (final d in drafts) {
    final isOwner = d['ownerId'] == null || d['ownerId'] == account;
    if (!isOwner && d['permission'] == 'semiPublic') continue;
    if (d['remoteListId'] != null) {
      try {
        if (snapshotHash(plazaSnapshot(d)) == d['lastPublishedHash']) {
          continue;
        }
      } catch (_) {}
    }
    cost++;
  }
  if (api.remaining != null && cost > api.remaining!) {
    throw FormatException(
        '今日剩余发布额度不足（本次预计消耗 $cost 次，剩余 ${api.remaining} 次）');
  }
  final approved = await plazaConfirm(
      context,
      '确认提交到广场',
      '${drafts.map((d) => "${d['title']} · ${d['publisherMode'] == 'r18' ? 'R18' : '全年龄过滤'} · ${plazaRows(d['items']).length} 部").join("\n")}\n\n'
          '本次预计消耗 $cost 次 · 今日剩余 ${api.remaining ?? "—"} 次\n'
          '将公开来源信息。仅对开启公开选项的清单上传自定义标签和备注。每日限 50 份，未改变的提交不扣次数。半公共协作由作者批准后生效。\n\n服务  $origin',
      confirm: '提交');
  if (!approved ||
      !context.mounted ||
      origin != api.endpoint ||
      account != api.user?['id']) {
    return false;
  }
  final id = drafts.first['remoteListId'];
  final path = batch
      ? '/lists/batch'
      : id == null
          ? '/lists'
          : '/lists/${plazaPath(id)}';
  final PlazaJson body = batch ? {'lists': payloads} : payloads.first;
  final digest = snapshotHash({
    'site': origin,
    'user': account,
    'path': path,
    'ids': drafts.map((d) => d['localId']).toList(),
    'payload': body
  });
  final key = drafts.first['submissionHash'] == digest
      ? drafts.first['submissionKey'] as String
      : plazaId();
  for (final d in drafts) {
    d['submissionHash'] = digest;
    d['submissionKey'] = key;
  }
  store.saveBatch(drafts);
  final response = await api.request(path,
      method: batch || id == null ? 'POST' : 'PUT',
      body: body,
      idempotency: key);
  final outputs = batch ? plazaRows(response['lists']) : [response];
  for (var i = 0; i < drafts.length; i++) {
    final d = drafts[i], result = outputs[i];
    d.remove('submissionKey');
    d.remove('submissionHash');
    if (result['proposalId'] != null) {
      d['proposalId'] = result['proposalId'];
    } else {
      d.remove('proposalId');
      d.addAll({
        'remoteListId': result['id'],
        'remoteVersion': result['version'],
        'remoteEndpoint': origin,
        'ownerId': d['ownerId'] ?? account,
        'lastPublishedAt': DateTime.now().millisecondsSinceEpoch,
        'lastPublishedHash': snapshotHash(plazaSnapshot(d)),
        'listType': result['listType'],
        'allAgeCount': result['allAgeCount'],
      });
    }
  }
  store.saveBatch(drafts);
  api.changed();
  if (context.mounted) {
    plazaMessage(
        context,
        response['proposalId'] != null
            ? '已提交，等待作者确认'
            : '已提交 · 今日剩余 ${api.remaining} 次');
  }
  return true;
}
