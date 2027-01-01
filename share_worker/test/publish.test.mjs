import assert from 'node:assert/strict';
import test from 'node:test';
import { setup, item, draft } from './helpers.mjs';

test('按来源原始字段分级，负面标签优先，用户标签和客户端判定均无效', async (t) => {
  const { publish, call } = await setup(t);
  const cases = [
    ['komiic', { sourceTags: ['gore'] }, true],
    ['picacg', { sourceTags: ['無H內容'], sourceCategories: ['一般'] }, true],
    ['picacg', { sourceTags: ['无H内容'], sourceCategories: ['一般'] }, true],
    ['picacg', { sourceTags: ['無H內容'], sourceCategories: ['耽美花園'] }, false],
    ['picacg', { sourceTags: ['無H內容'], sourceCategories: ['猟奇'] }, false],
    ['picacg', { sourceCategories: ['無Ｈ內容'], userTags: ['gore'] }, true],
    ['picacg', { userTags: ['無H內容'], allAgeEligible: true }, false],
    ['ehentai', { sourceCategories: ['Non-H'], sourceTags: ['black|asmr、maguro'] }, true],
    ['ehentai', { sourceCategories: ['Non-H'], sourceTags: ['sm64|bl2|glasses'] }, true],
    ['ehentai', { sourceCategories: ['Non-H'], sourceTags: ['血液|blood|百合'] }, true],
    ['ehentai', { sourceTags: ['Non-H'] }, false],
    ['ehentai', { sourceCategories: ['Non-H'], sourceTags: ['male:tentacles'] }, false],
    ['pixiv', { xRestrict: 0, isMasked: false, sourceTags: ['花🌼'] }, true],
    ['pixiv', { xRestrict: 0, isMasked: false, sourceTags: ['風景（Ｒ－１８Ｇ）'] }, false],
    ['pixiv', { xRestrict: 0, isMasked: false, sourceTags: ['BL1000users入り'] }, false],
    ['pixiv', { xRestrict: 0, isMasked: false, sourceTags: ['NTR100users入り'] }, false],
    ['pixiv', { xRestrict: 0, sourceTags: ['花'] }, false],
    ['pixiv', { xRestrict: 0, isMasked: false }, false],
    ['jm', { sourceTags: ['非H'] }, false],
    ['nhentai', { sourceTags: ['non-h'] }, false],
    ['custom', { sourceTags: ['無H內容'] }, false],
  ];
  const items = cases.map(([sourceKey, options], i) =>
    item(sourceKey, { ...options, sourceComicId: String(i) }),
  );
  const { id, listType } = await publish(draft({ items, listType: 1, publishUserTags: true }));
  assert.equal(listType, 2);
  const full = await call('/lists/' + id + '?tier=r18');
  assert.deepEqual(
    full.items.map((i) => i.allAgeEligible),
    cases.map((c) => c[2]),
  );
  const restricted = await publish(draft({ publisherMode: 'r18' }));
  assert.equal(restricted.listType, 3);
  await call('/lists/' + restricted.id, { status: 404 });
});

test('拒绝无来源、重复作品、路径、空清单、超长字段和超过 100 项的快照', async (t) => {
  const { publish, call } = await setup(t);
  for (const body of [
    { items: [] },
    { items: [item(), item()] },
    { items: [item('local_work::a')] },
    { items: [item('local_download')] },
    { items: [item('local_album::a')] },
    { items: [item('jm', { sourceComicId: 'declarative:inst:1' })] },
    { items: [item('jm', { sourceComicId: 'js:custom_js_a:1' })] },
    { items: [item('jm', { sourceComicId: '../secret' })] },
    { items: [item('', { localPath: 'private' })] },
    { items: [item('ehentai', { sourceComicId: '' })] },
    { title: '😀'.repeat(41) },
    { themeTags: ['a', 'b', 'c', 'd', 'e', 'f'] },
    { comiket: 301 },
    { permission: 'root' },
    { publishUserTags: true, items: [item('jm', { userTags: ['a', 'a'] })] },
    { publishUserTags: true, items: [item('jm', { userTags: ['换\n行'] })] },
    { publishUserTags: true, items: [item('jm', { userNote: '😀'.repeat(501) })] },
    { items: Array.from({ length: 101 }, (_, i) => item('jm', { sourceComicId: String(i) })) },
  ])
    await publish(draft(body), '1', undefined, 400);
  const hundred = Array.from({ length: 100 }, (_, i) =>
    item('komiic', { sourceComicId: String(i), userNote: '本地私密' }),
  );
  const result = await publish(draft({ items: hundred }));
  assert.equal(result.remaining, 49);
  assert.equal((await call('/lists/' + result.id)).items[0].userNote, '');
});

test('并发创建保持幂等，旧版本不能覆盖，重复更新不扣额度', async (t) => {
  const { publish, call, put } = await setup(t);
  const [a, b] = await Promise.all([publish(draft(), '1', 'same'), publish(draft(), '1', 'same')]);
  assert.equal(a.id, b.id);
  assert.equal(a.remaining, b.remaining);
  await publish(draft({ title: '不同' }), '1', 'same', 409);
  assert.equal((await put(a.id, draft())).remaining, 49);
  const raced = await Promise.allSettled([
    put(a.id, draft({ title: 'a' })),
    put(a.id, draft({ title: 'b' })),
  ]);
  assert.equal(raced.filter((r) => r.status === 'fulfilled').length, 1);
  await put(a.id, draft({ title: '旧版' }), '1', 412);
  assert.equal((await call('/me', { as: '1' })).remaining, 48);
  const stored = await call('/lists/' + a.id);
  assert.equal(stored.version, 2);
  assert.equal((await call('/lists')).lists.length, 1);
});

test('账号跨设备最后一个额度并发争用、批量原子回滚、北京时间零点重置', async (t) => {
  const { publish, call, signIn, clock, sqlite } = await setup(t);
  const batch = (lists) =>
    call('/lists/batch', {
      method: 'POST',
      as: '1',
      headers: { 'Idempotency-Key': 'bulk' },
      body: { lists },
      status: 429,
    });
  await publish();
  sqlite.exec('UPDATE daily_quota SET used=49');
  const e = await batch([draft(), draft()]);
  assert.equal(e.error.resetAt, Date.parse('2026-11-01T16:00:00Z'));
  assert.equal((await call('/lists')).lists.length, 1);
  const previousToken = await signIn('1');
  await signIn('1');
  const attempts = await Promise.allSettled([publish(draft(), '1'), publish(draft(), previousToken)]);
  assert.equal(attempts.filter((r) => r.status === 'fulfilled').length, 1);
  assert.equal((await call('/lists')).lists.length, 2);
  const result = await publish(draft(), '1', undefined, 429);
  assert.equal(result.error.code, 'quota');
  clock.now = e.error.resetAt;
  assert.equal((await publish()).remaining, 49);
});

test('正文写入失败不会留下摘要、幂等键或额度记录', async (t) => {
  const { sqlite, publish, call } = await setup(t);
  sqlite.exec("CREATE TRIGGER fail BEFORE INSERT ON list_bodies BEGIN SELECT RAISE(ABORT,'offline');END;");
  await publish(draft(), '1', 'retry', 500);
  assert.equal((await call('/lists')).lists.length, 0);
  assert.equal((await call('/me', { as: '1' })).remaining, 50);
  sqlite.exec('DROP TRIGGER fail');
  assert.equal((await publish(draft(), '1', 'retry')).remaining, 49);
});

test('分级升级期间阻断旧快照，可由管理员分批重算且不改变 updated_at', async (t) => {
  const { sqlite, publish, call, post, clock } = await setup(t);
  const { id } = await publish();
  const before = sqlite.prepare('SELECT updated_at FROM share_lists WHERE id=?').get(id).updated_at;
  clock.now += 60_000;
  sqlite.exec('UPDATE share_lists SET rule_version=0');
  await call('/lists/' + id, { status: 404 });
  await post('/admin/recalculate', {}, '1', 403);
  assert.equal((await post('/admin/recalculate', {}, '3')).updated, 1);
  assert.equal((await call('/lists/' + id)).version, 2);
  assert.equal(sqlite.prepare('SELECT updated_at FROM share_lists WHERE id=?').get(id).updated_at, before);
  assert.equal((await post('/admin/recalculate', {}, '3')).updated, 0);
});
