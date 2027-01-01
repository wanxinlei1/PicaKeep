import test from 'node:test';
import assert from 'node:assert/strict';
import { build } from 'esbuild';
import { Miniflare, convertV4MiniflareOptions } from 'miniflare';
import { database, draft, item } from './helpers.mjs';
import { digest, randomHex } from '../src/common.mjs';

test('本地 workerd + D1 验收发布、协作、缓存、下架、额度、版本回滚', async (t) => {
  const bundle = await build({
    entryPoints: ['src/index.mjs'],
    write: false,
    bundle: true,
    format: 'esm',
    target: 'es2022',
  });
  const worker = new Miniflare(
    convertV4MiniflareOptions({
      workers: [
        {
          name: 'plaza',
          script: bundle.outputFiles[0].text,
          modules: true,
          compatibilityDate: '2026-06-01',
          d1Databases: ['DB'],
          bindings: { ADMIN_GITHUB_IDS: '3' },
        },
      ],
    }),
  );
  t.after(async () => worker.dispose());
  const db = await worker.getD1Database('DB');
  // 用 SQLite 拆分迁移语句，保留含分号的触发器。D1 执行实际建表与索引。
  const local = database().sqlite;
  const schema = local.prepare('SELECT sql FROM sqlite_schema WHERE sql IS NOT NULL ORDER BY rowid').all();
  local.close();
  await db.batch(schema.map((r) => db.prepare(r.sql)));
  const sessions = {};
  for (const id of ['1', '2', '3']) {
    const token = randomHex();
    sessions[id] = token;
    await db
      .prepare('INSERT INTO authors VALUES(?,?,?,?,?)')
      .bind(id, 'user' + id, id, '', Date.now())
      .run();
    await db
      .prepare('INSERT INTO app_sessions VALUES(?,?,?)')
      .bind(await digest(token), id, Date.now() + 3600000)
      .run();
  }
  async function run(method, path, body, user, status = 200, headers = {}) {
    if (user) headers.Authorization = 'Bearer ' + sessions[user];
    const response = await worker.dispatchFetch('https://local.invalid/api/v1' + path, {
      method,
      headers,
      body: body ? JSON.stringify(body) : undefined,
    });
    const data = response.status === 304 ? {} : await response.json();
    assert.equal(response.status, status, method + ' ' + path + ' ' + JSON.stringify(data).slice(0, 250));
    return { data, headers: response.headers };
  }
  const body = draft({
    items: [item('jm', { author: 'hidden' }), item('komiic', { author: 'visible' })],
    permission: 'semiPublic',
  });
  const create = (key, status = 200) => run('POST', '/lists', body, '1', status, { 'Idempotency-Key': key });
  const { data } = await create('once');
  assert.equal((await create('once')).data.id, data.id);
  const path = '/lists/' + data.id;
  assert.equal(data.listType, 2);
  const { headers, data: safe } = await run('GET', path);
  assert.equal(safe.items.length, 1);
  await run('GET', path, null, null, 304, { 'If-None-Match': headers.get('ETag') });
  assert.equal((await run('GET', path + '?tier=r18')).data.items.length, 2);
  assert.equal((await run('GET', '/lists')).data.lists[0].totalCount, 1);
  assert.equal((await run('GET', '/lists?artist=hidden')).data.lists.length, 0);
  assert.equal((await run('GET', '/lists?artist=visible')).data.lists.length, 1);
  assert.equal((await run('GET', '/lists?artist=hidden&tier=r18')).data.lists.length, 1);
  const proposed = await run('PUT', path, { ...body, title: '新名称', expectedVersion: 1 }, '2', 202);
  await run('POST', '/proposals/' + proposed.data.proposalId + '/approve', {}, '1');
  assert.equal((await run('GET', '/me', null, '2')).data.remaining, 49);
  assert.equal(
    (await run('GET', path, null, null, 200, { 'If-None-Match': headers.get('ETag') })).data.title,
    '新名称',
  );
  assert.equal((await run('GET', '/lists')).data.lists[0].title, '新名称');
  await run('PUT', path, { ...body, expectedVersion: 1 }, '1', 412);
  await run('POST', path + '/report', { reason: '原因' }, '2');
  assert.equal((await run('GET', '/admin/reports', null, '3')).data.reports.length, 1);
  await run('POST', '/admin' + path, { reason: '处理', action: 'hide' }, '3');
  await run('GET', path, null, null, 404);
  await run('GET', path + '?tier=r18', null, null, 404);
  assert.equal((await run('GET', '/lists')).data.lists.length, 0);
  assert.equal((await run('GET', '/lists?artist=visible')).data.lists.length, 0);
  await run('POST', '/admin' + path, { reason: '恢复', action: 'restore' }, '3');
  assert.equal((await run('GET', '/lists')).data.lists.length, 1);
  await db.prepare("UPDATE daily_quota SET used=50 WHERE user_id='1'").run();
  await create('overflow', 429);
  assert.equal((await db.prepare('SELECT count(*) AS n FROM share_lists').first()).n, 1);
});
