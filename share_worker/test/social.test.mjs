import assert from 'node:assert/strict';
import test from 'node:test';
import { setup, item, draft } from './helpers.mjs';

test('权限以服务端为准，自己的改动无需审批，public 编辑通知作者，外人不可删除', async (t) => {
  const { call, publish, put } = await setup(t);
  const { id } = await publish();
  await put(id, draft({ isOwner: true, permission: 'public' }), '2', 403);
  await put(id, draft({ permission: 'public' }));
  const edit = draft({ title: '新版', expectedVersion: 2, permission: 'public' });
  await put(id, { ...edit, publisherMode: 'r18' }, '2', 403);
  await put(id, { ...edit, permission: 'private' }, '2', 403);
  await put(id, edit, '2');
  assert.equal((await call('/me', { as: '2' })).remaining, 49);
  const received = await call('/me/notifications', { as: '1' });
  assert.equal(received.unread, 1);
  assert.equal(received.notifications[0].listId, id);
  await call('/lists/' + id, { method: 'DELETE', as: '2', status: 403 });
  await call('/lists/' + id, { method: 'DELETE', as: '1' });
  await call('/lists/' + id, { status: 404 });
  assert.equal((await call('/me', { as: '1' })).remaining, 48);
});

test('半公共提议的通过、拒绝、撤回、版本冲突及余额', async (t) => {
  const { call, publish, put, post } = await setup(t);
  const body = draft({ permission: 'semiPublic' });
  const { id } = await publish(body);
  const propose = () => put(id, { ...body, title: '提议修改' }, '2', 202);
  const quota = async (user) => (await call('/me', { as: user })).remaining;
  const { proposalId: p1 } = await propose();
  assert.equal((await call('/lists/' + id)).title, body.title);
  assert.equal((await call('/me/proposals', { as: '1' })).proposals[0].id, p1);
  assert.deepEqual((await call('/me/proposals', { as: '4' })).proposals, []);
  await post('/proposals/' + p1 + '/approve', {}, '3', 403);
  await post('/proposals/' + p1 + '/withdraw', {}, '2');
  const { proposalId: p1Retry } = await put(id, { ...body, title: '提议修改' }, '2', 202, 'same-proposal-key');
  await post('/proposals/' + p1Retry + '/withdraw', {}, '2');
  // 撤回后提交者幂等键被清理，相同键可重新提交生成新提议。
  const { proposalId: p1Again } = await put(id, { ...body, title: '提议修改' }, '2', 202, 'same-proposal-key');
  assert.notEqual(p1Again, p1Retry);
  await post('/proposals/' + p1Again + '/withdraw', {}, '2');
  const { proposalId: p2 } = await propose();
  await post('/proposals/' + p2 + '/reject', {}, '1');
  assert.equal(await quota('2'), 50);
  const { proposalId: p3 } = await propose();
  const { proposalId: p4 } = await put(id, { ...body, title: '另一个' }, '4', 202);
  await post('/proposals/' + p3 + '/approve', {}, '1');
  await post('/proposals/' + p3 + '/approve', {}, '1', 404);
  // 审批 p3 推进版本后，旧基准版本的 p4 已被自动置为 obsolete。
  assert.deepEqual((await call('/me/proposals', { as: '1' })).proposals, []);
  await post('/proposals/' + p4 + '/approve', {}, '1', 404);
  assert.equal((await call('/lists/' + id)).title, '提议修改');
  assert.equal(await quota('1'), 49);
  assert.equal(await quota('2'), 49);
  assert.equal(await quota('4'), 50);
});

test('举报只通知管理员，整改只通知作者，原因必填；隐藏影响全部入口，恢复保留分级', async (t) => {
  const { call, publish, post, sqlite } = await setup(t);
  const { id } = await publish(draft({ items: [item(), item('jm')] }));
  const url = '/lists/' + id;
  const admin = '/admin/lists/' + id;
  const report = url + '/report';
  const inbox = (user) => call('/me/notifications', { as: user });
  await post(report, { reason: 'test' }, '1', 403);
  await post(report, { reason: '' }, '2', 400);
  await post(report, { reason: '需要检查' }, '2');
  assert.equal((await inbox('2')).unread, 0);
  assert.equal((await call('/me', { as: '3' })).pendingReports, 1);
  assert.equal((await call('/me', { as: '2' })).pendingReports, 0);
  const { notifications } = await inbox('3');
  assert.equal(notifications.length, 1);
  await post('/me/notifications/read', { id: notifications[0].id }, '2');
  assert.equal((await inbox('3')).unread, 1);
  await post('/me/notifications/read', { id: notifications[0].id }, '3');
  assert.equal((await inbox('3')).unread, 0);
  await post(admin, { action: 'hide', isAdmin: true }, '2', 403);
  await post(admin, { action: 'hide', reason: ' ' }, '3', 400);
  await post(admin, { action: 'notice', reason: '提醒', pinned: true, recommended: true }, '3');
  assert.equal((await call(url)).pinned, true);
  // feature 仅调整置顶/推荐并记审计，不发整改通知。
  await post(admin, { action: 'feature', reason: '取消置顶', pinned: false, recommended: true }, '3');
  assert.equal((await call(url)).pinned, false);
  assert.equal((await inbox('1')).unread, 1);
  await call(url + '/save', { as: '2', method: 'PUT', body: { value: true } });
  await call(url + '/recent', { as: '2', method: 'PUT', body: { value: true } });
  await post(admin, { action: 'hide', reason: '待复核' }, '3');
  assert.equal((await inbox('1')).unread, 2);
  assert.equal((await inbox('2')).unread, 0);
  await post('/me/notifications/read', {}, '1');
  assert.equal((await inbox('1')).unread, 0);
  for (const tier of ['r18', 'all_age']) {
    await call(url + '?tier=' + tier, { status: 404 });
    assert.deepEqual((await call('/lists?tier=' + tier + '&sort=hot&q=清单')).lists, []);
    // 作者自己的 mine 列表仍可见 hidden 清单以便整改；saved/recent 严格排除。
    assert.equal(
      (await call('/me/lists?tier=' + tier + '&kind=mine', { as: '1' })).lists[0]?.id,
      id,
    );
    for (const kind of ['saved', 'recent']) {
      assert.deepEqual(
        (await call('/me/lists?tier=' + tier + '&kind=' + kind, { as: '2' })).lists,
        [],
      );
    }
  }
  // /me/lists/:id 对作者和管理员返回 hidden 详情（no-store），对外人 404。
  const ownerHidden = await call('/me/lists/' + id, { as: '1' });
  assert.equal(ownerHidden.status, 'hidden');
  assert.match(ownerHidden._response.headers.get('Cache-Control'), /no-store/);
  assert.equal((await call('/me/lists/' + id, { as: '3' })).status, 'hidden');
  await call('/me/lists/' + id, { as: '2', status: 404 });
  // 对隐藏清单执行 react/report 返回 404（非 412）。
  await call(url + '/like', { as: '2', method: 'PUT', body: { value: true }, status: 404 });
  await post(report, { reason: '隐藏中举报' }, '2', 404);
  // 作者可整改自己的 hidden 清单，更新后仍保持 hidden，外人不能改。
  const fix = draft({ title: '整改后标题', items: [item(), item('jm')], expectedVersion: 1 });
  await call(url, { method: 'PUT', as: '2', body: fix, status: 404 });
  await call(url, { method: 'PUT', as: '1', body: fix, headers: { 'Idempotency-Key': 'fix-hidden' } });
  assert.equal((await call('/me/lists/' + id, { as: '1' })).status, 'hidden');
  assert.equal((await call('/me/lists/' + id, { as: '1' })).title, '整改后标题');
  const queue = await call('/admin/reports', { as: '3' });
  assert.deepEqual(queue.reports, []);
  assert.equal((await call('/me', { as: '3' })).pendingReports, 0);
  assert.equal(queue.hidden[0].id, id);
  await post(admin, { action: 'restore', reason: '恢复' }, '3');
  assert.equal((await call(url)).listType, 2);
  assert.equal(sqlite.prepare('SELECT count(*) AS n FROM moderation').get().n, 4);
  assert.equal((await call('/me', { as: '3' })).remaining, 50);
});

test('混合清单卡片、搜索、热榜和封面不暴露隐藏内容，缓存只用于公开数据', async (t) => {
  const { call, publish } = await setup(t);
  const hidden = item('jm', { sourceComicId: 'private', title: 'hidden-title' });
  const { id } = await publish(
    draft({ items: [hidden, item()], permission: 'public', comiket: 100, themeTags: ['花'] }),
  );
  await publish(draft({ items: [hidden], title: 'R18-only', themeTags: ['花'] }));
  for (const query of [
    'section=hot',
    'section=public',
    'section=artist',
    'section=comiket&comiket=100',
    'section=category&tag=花',
    'sort=hot',
    'sort=month',
    'sort=random',
    'q=' + id,
    'authorId=1',
  ]) {
    const page = await call('/lists?' + query);
    assert.equal(page.lists.length, 1);
    const [summary] = page.lists;
    assert.equal(summary.totalCount, 1);
    assert.equal(summary.coverRef.sourceKey, 'komiic');
    assert.equal(summary.items, undefined);
    assert.ok(!JSON.stringify(summary).includes('private'));
  }
  const page = await call('/lists/' + id);
  assert.equal(page.items.length, 1);
  const tag = page._response.headers.get('ETag');
  assert.ok(tag);
  await call('/lists/' + id, { headers: { 'If-None-Match': tag }, status: 304 });
  const full = await call('/lists/' + id + '?tier=r18', { headers: { 'If-None-Match': tag } });
  assert.equal(full.items.length, 2);
  assert.equal(full.coverRef.sourceComicId, 'private');
  const mine = await call('/me/lists', { as: '1' });
  assert.match(mine._response.headers.get('Cache-Control'), /no-store/);
  assert.equal((await call('/lists?tier=r18')).lists.length, 2);
  await call('/lists?tier=unknown', { status: 400 });
});

test('点赞、收藏、足迹按账号隔离，游标分页不重读', async (t) => {
  const { publish, call, clock } = await setup(t);
  const ids = [];
  for (let i = 0; i < 7; i++) {
    clock.now += 100;
    const { id } = await publish(draft({ title: '清单' + i }));
    ids.push(id);
    await call('/lists/' + id + '/recent', { method: 'PUT', body: { value: true }, as: '2' });
  }
  for (const path of ['/save', '/like', '/like']) {
    await call('/lists/' + ids[0] + path, { method: 'PUT', body: { value: true }, as: '2' });
  }
  const mine = await call('/me/lists?kind=saved', { as: '2' });
  assert.equal(mine.lists.length, 1);
  assert.equal(mine.lists[0].likes, 1);
  const recent = await call('/me/lists?kind=recent', { as: '2' });
  assert.equal(recent.lists.length, 5);
  assert.equal(recent.lists[0].id, ids.at(-1));
  assert.equal((await call('/lists?sort=hot')).lists[0].id, ids[0]);
  assert.equal((await call('/me/lists/' + ids[0] + '/state', { as: '2' })).liked, true);
  assert.equal((await call('/me/lists/' + ids[0] + '/state', { as: '1' })).saved, false);
  await call('/lists/' + ids[0] + '/like', { method: 'PUT', body: { value: false }, as: '2' });
  assert.equal((await call('/lists/' + ids[0])).likes, 0);
  for (const sort of ['latest', 'hot', 'month', 'random']) {
    let cursor = '';
    const seen = [];
    do {
      const page = await call('/lists?limit=2&sort=' + sort + '&cursor=' + cursor);
      seen.push(...page.lists.map((i) => i.id));
      cursor = page.nextCursor;
    } while (cursor && seen.length <= ids.length);
    assert.deepEqual(seen.sort(), ids.slice().sort());
  }
});

test('按画师原署名匹配，混合清单去重，更新删除均移除旧索引', async (t) => {
  const { publish, put, call, sqlite } = await setup(t);
  const { id } = await publish(
    draft({
      items: [
        item('jm', { author: '日落' }),
        item('jm', { author: 'Echo', sourceComicId: 'another' }),
        item('komiic', { author: ' echo ' }),
      ],
    }),
  );
  const search = async (suffix) =>
    (await call('/lists?section=artist&artist=' + suffix)).lists.map((l) => l.id);
  assert.deepEqual(await search('日落'), []);
  assert.deepEqual(await search('日落&tier=r18'), [id]);
  assert.deepEqual(await search('ECHO'), [id]);
  assert.deepEqual(await search('Ech'), []);
  assert.deepEqual(await search('昵称1'), []);
  assert.equal(sqlite.prepare('SELECT count(*) AS n FROM list_artists').get().n, 2);
  await put(id, draft({ items: [item('komiic', { author: '夜空' })] }));
  assert.deepEqual(await search('日落&tier=r18'), []);
  assert.deepEqual(await search('Echo'), []);
  assert.deepEqual(await search('夜空'), [id]);
  await call('/lists/' + id, { method: 'DELETE', as: '1' });
  assert.equal(sqlite.prepare('SELECT count(*) AS n FROM list_artists').get().n, 0);
});

test('全年龄档通知与未读数过滤 R18 清单，作者的 hidden 整改通知保留，react/report 遵守档位', async (t) => {
  const { publish, call, post } = await setup(t);
  const { id: r18Id } = await publish(draft({ publisherMode: 'r18' }));
  // 全年龄档下对 R18 清单点赞或举报返回 404。
  await call('/lists/' + r18Id + '/like?tier=all_age', {
    method: 'PUT',
    as: '2',
    body: { value: true },
    status: 404,
  });
  await post('/lists/' + r18Id + '/report?tier=all_age', { reason: '越档举报' }, '2', 404);
  // R18 档下可举报并产生管理员通知。
  await post('/lists/' + r18Id + '/report?tier=r18', { reason: '待审' }, '2');
  assert.equal((await call('/me?tier=all_age', { as: '3' })).unread, 0);
  assert.equal((await call('/me/notifications?tier=all_age', { as: '3' })).notifications.length, 0);
  assert.equal((await call('/me?tier=r18', { as: '3' })).unread, 1);
  assert.equal((await call('/me/notifications?tier=r18', { as: '3' })).notifications.length, 1);
  // 全年龄档作者仍能看到 /me/lists/:id 的 404（不漏 R18 hidden），R18 档可见。
  await post('/admin/lists/' + r18Id, { action: 'hide', reason: '隐藏R18' }, '3');
  await call('/me/lists/' + r18Id + '?tier=all_age', { as: '1', status: 404 });
  assert.equal((await call('/me/lists/' + r18Id + '?tier=r18', { as: '1' })).status, 'hidden');
  assert.equal((await call('/me?tier=all_age', { as: '1' })).unread, 0);
  assert.equal((await call('/me?tier=r18', { as: '1' })).unread, 1);
});
