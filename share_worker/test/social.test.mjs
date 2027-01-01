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
  const { proposalId: p2 } = await propose();
  await post('/proposals/' + p2 + '/reject', {}, '1');
  assert.equal(await quota('2'), 50);
  const { proposalId: p3 } = await propose();
  const { proposalId: p4 } = await put(id, { ...body, title: '另一个' }, '4', 202);
  await post('/proposals/' + p3 + '/approve', {}, '1');
  await post('/proposals/' + p3 + '/approve', {}, '1', 404);
  await post('/proposals/' + p4 + '/approve', {}, '1', 412);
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
    for (const kind of ['mine', 'saved', 'recent']) {
      assert.deepEqual(
        (await call('/me/lists?tier=' + tier + '&kind=' + kind, { as: kind === 'mine' ? '1' : '2' })).lists,
        [],
      );
    }
  }
  const queue = await call('/admin/reports', { as: '3' });
  assert.deepEqual(queue.reports, []);
  assert.equal((await call('/me', { as: '3' })).pendingReports, 0);
  assert.equal(queue.hidden[0].id, id);
  await post(admin, { action: 'restore', reason: '恢复' }, '3');
  assert.equal((await call(url)).listType, 2);
  assert.equal(sqlite.prepare('SELECT count(*) AS n FROM moderation').get().n, 3);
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
