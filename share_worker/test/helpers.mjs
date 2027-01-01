import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { makeWorker } from '../src/index.mjs';
import { digest, randomHex } from '../src/common.mjs';

// 仅测试适配器。生产只依赖 Worker 的 D1 binding；本地也对同一迁移执行 SQL。
export function database() {
  const sqlite = new DatabaseSync(':memory:');
  const migrations = new URL('../migrations/', import.meta.url);
  for (const file of readdirSync(migrations)
    .filter((file) => file.endsWith('.sql'))
    .sort()) {
    sqlite.exec(readFileSync(new URL(file, migrations), 'utf8'));
  }
  return {
    sqlite,
    prepare(sql) {
      const statement = sqlite.prepare(sql);
      let args = [];
      return {
        bind(...params) {
          args = params;
          return this;
        },
        first() {
          return statement.get(...args);
        },
        all() {
          return { results: statement.all(...args) };
        },
        run() {
          return statement.run(...args);
        },
      };
    },
    batch(ops) {
      sqlite.exec('BEGIN');
      try {
        const results = ops.map((op) => op.all());
        sqlite.exec('COMMIT');
        return results;
      } catch (error) {
        sqlite.exec('ROLLBACK');
        throw error;
      }
    },
  };
}

export async function setup(t, fetcher = () => assert.fail('unexpected upstream request')) {
  const db = database();
  const { sqlite } = db;
  t.after(() => sqlite.close());
  const env = { DB: db, GITHUB_CLIENT_ID: 'test-only', ADMIN_GITHUB_IDS: '3' };
  const clock = { now: Date.parse('2026-11-01T15:00:00Z') };
  const worker = makeWorker(fetcher, () => clock.now);
  const sessions = {};
  async function signIn(who) {
    const token = randomHex();
    sqlite
      .prepare('INSERT OR IGNORE INTO authors VALUES (?,?,?,?,?)')
      .run(who, 'u' + who, '昵称' + who, '', clock.now);
    sqlite.prepare('INSERT INTO app_sessions VALUES(?,?,?)').run(await digest(token), who, clock.now + 1e9);
    sessions[who] = token;
    return token;
  }
  for (const who of ['1', '2', '3', '4']) await signIn(who);
  async function call(path, { method = 'GET', as, body, headers = {}, status = 200 } = {}) {
    if (as) headers.Authorization = 'Bearer ' + (sessions[as] || as);
    const req = new Request('https://test.invalid/api/v1' + path, {
      method,
      headers,
      body: body ? JSON.stringify(body) : undefined,
    });
    const res = await worker.fetch(req, env);
    const data = res.status === 304 ? {} : await res.json();
    assert.equal(res.status, status, method + ' ' + path + ' ' + JSON.stringify(data).slice(0, 300));
    return Object.assign(data, { _response: res });
  }
  const publish = (body = draft(), as = '1', key = crypto.randomUUID(), status = 200) =>
    call('/lists', { method: 'POST', body, as, headers: { 'Idempotency-Key': key }, status });
  const put = (id, body, as = '1', status = 200, key) =>
    call('/lists/' + id, {
      method: 'PUT',
      body: { expectedVersion: 1, ...body },
      as,
      headers: key ? { 'Idempotency-Key': key } : {},
      status,
    });
  const post = (path, body, as, status = 200) => call(path, { method: 'POST', body, as, status });
  return { db, sqlite, call, publish, put, post, clock, env, signIn };
}

export function item(sourceKey = 'komiic', other = {}) {
  return { sourceKey, sourceComicId: 'item-1', title: '作品', author: '画师', ...other };
}
export function draft(other = {}) {
  return { title: '清单', items: [item()], ...other };
}
