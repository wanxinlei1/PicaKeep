import {
  assertWrite,
  atomic,
  check,
  day,
  digest,
  first,
  id,
  json,
  notification,
  query,
  requireAccess,
  requireFound,
  requireVersion,
  rows,
  text,
} from './common.mjs';
import { classifyList, ruleVersion } from './rating.mjs';

function updateStatements(db, listId, previous, data, now, owner, { keepUpdatedAt = false } = {}) {
  const { summary, hash, hasArtist, safeArtist, body } = data;
  const timestamp = previous && keepUpdatedAt ? previous.updated_at : now;
  const fields = [JSON.stringify(summary), hash, ruleVersion, summary.listType, +hasArtist, +safeArtist, timestamp];
  if (previous) {
    return [
      assertWrite(
        db,
        'EXISTS (SELECT 1 FROM share_lists WHERE id=? AND version=? AND status=?)',
        listId,
        previous.version,
        previous.status,
      ),
      query(
        db,
        `UPDATE share_lists SET summary=?,content_hash=?,rule_version=?,list_type=?,
        has_artist=?,safe_artist=?,updated_at=?,version=version+1 WHERE id=?`,
        ...fields,
        listId,
      ),
      query(
        db,
        `INSERT INTO list_bodies(list_id,body) VALUES(?,?)
        ON CONFLICT(list_id) DO UPDATE SET body=excluded.body`,
        listId,
        body,
      ),
    ];
  }
  return [
    query(
      db,
      `INSERT INTO share_lists(summary,content_hash,rule_version,list_type,has_artist,
      safe_artist,updated_at,id,created_at,author_id,version,shuffle)
      VALUES(?,?,?,?,?,?,?,?,?,?,1,?)`,
      ...fields,
      listId,
      now,
      owner,
      Math.floor(Math.random() * 2147483647),
    ),
    query(db, 'INSERT INTO list_bodies(list_id,body) VALUES(?,?)', listId, body),
  ];
}

async function prepare(ctx, data, listId, version, approvedBy) {
  const { db, user, now } = ctx;
  const { summary, hash } = data;
  const result = {
    listType: summary.listType,
    totalCount: summary.totalCount,
    allAgeCount: summary.allAgeCount,
  };
  if (!listId) {
    const newId = id();
    return {
      charge: 1,
      changes: updateStatements(db, newId, null, data, now, user.id),
      result: { id: newId, version: 1, ...result },
    };
  }
  const previous = await first(db, 'SELECT * FROM share_lists WHERE id=?', listId);
  requireFound(previous && (previous.status === 'published' || previous.status === 'hidden'));
  const original = JSON.parse(previous.summary);
  const owner = previous.author_id;
  const editor = approvedBy || user.id;
  const collaborative = editor !== owner;
  requireFound(previous.status === 'published' || !collaborative);
  if (collaborative) {
    requireAccess(
      original.permission !== 'private' &&
        original.permission === summary.permission &&
        original.publishUserTags === summary.publishUserTags &&
        original.publisherMode === summary.publisherMode,
    );
  }
  if (approvedBy) requireAccess(original.permission === 'semiPublic' && user.id === owner);
  requireVersion(version === previous.version);
  if (previous.content_hash === hash) {
    return {
      charge: 0,
      result: { id: listId, version, ...result },
      changes: [
        assertWrite(
          db,
          `EXISTS (SELECT 1 FROM share_lists WHERE id=? AND version=? AND status='published')`,
          listId,
          version,
        ),
      ],
    };
  }
  if (collaborative && original.permission === 'semiPublic' && !approvedBy) {
    const proposalId = id();
    return {
      charge: 0,
      pending: true,
      result: { proposalId, status: 'pending' },
      changes: [
        assertWrite(
          db,
          `EXISTS (SELECT 1 FROM share_lists WHERE id=? AND version=? AND status='published')`,
          listId,
          version,
        ),
        query(
          db,
          `INSERT INTO proposals(id,list_id,submitter_id,expected_version,payload,created_at)
        VALUES(?,?,?,?,?,?)`,
          proposalId,
          listId,
          editor,
          version,
          JSON.stringify({ ...data.meta, items: JSON.parse(data.body).items, listType: summary.listType }),
          now,
        ),
        notification(db, owner, 'approval', '有一条协作修改待确认', listId, now, proposalId),
      ],
    };
  }
  const changes = updateStatements(db, listId, previous, data, now);
  changes.push(
    query(
      db,
      "UPDATE proposals SET status='obsolete',payload='{}' WHERE list_id=? AND status='pending' AND expected_version<=?",
      listId,
      previous.version,
    ),
  );
  if (collaborative && !approvedBy) {
    changes.push(notification(db, owner, 'update', '公共清单已收到协作修改', listId, now));
  }
  return { charge: 1, changes, result: { id: listId, version: version + 1, ...result } };
}

const debit = (db, user, now, n) =>
  query(
    db,
    `INSERT INTO daily_quota(user_id,day,used) VALUES(?,?,?)
  ON CONFLICT(user_id,day) DO UPDATE SET used=used+excluded.used`,
    user,
    day(now),
    n,
  );

async function previousRequest(db, user, key, now, hash) {
  const match = await first(
    db,
    'SELECT result,request_hash FROM idempotency WHERE user_id=? AND key=? AND expires_at>?',
    user,
    key,
    now,
  );
  if (!match) return null;
  check(match.request_hash === hash, 409, 'key_reused', '同一幂等键不能提交不同内容');
  const outcome = JSON.parse(match.result);
  return json(outcome, outcome.status === 'pending' ? 202 : 200);
}

// 先读版本并构造完整快照，再在同一个 D1 batch 校验版本、写所有正文和扣额度。
// 重试凭据与精确响应一起保存，丢失首个响应后仍返回同一版本和剩余额度。
export async function publish(ctx, listId = null, batch = false) {
  const { user, db, now, req, body } = ctx;
  const key = text(req.headers.get('Idempotency-Key'), 128, !listId);
  const hash = key ? await digest(req.method + ctx.url.pathname + JSON.stringify(body)) : null;
  if (key) {
    const old = await previousRequest(db, user.id, key, now, hash);
    if (old) return old;
  }
  const requested = batch ? body.lists : [body];
  check(Array.isArray(requested) && requested.length >= 1 && requested.length <= 5);
  const targets = new Set();
  const writes = [];
  for (const draft of requested) {
    const data = await classifyList(draft);
    const target = batch ? text(draft.id, 64) : listId;
    if (target) {
      check(!targets.has(target));
      targets.add(target);
      if (batch) {
        const current = await first(db, 'SELECT author_id FROM share_lists WHERE id=?', target);
        requireAccess(current?.author_id === user.id);
      }
    }
    const expected = req.headers.get('If-Match');
    const version = expected && !batch ? Number(expected.replace(/^"|"$/g, '')) : draft.expectedVersion;
    writes.push(await prepare(ctx, data, target, version));
  }
  const n = writes.reduce((sum, w) => sum + w.charge, 0);
  const ops = writes.flatMap((w) => w.changes);
  if (n) ops.push(debit(db, user.id, now, n));
  const result = batch ? { lists: writes.map((w) => w.result) } : writes[0].result;
  const remaining = '50 - coalesce((SELECT used FROM daily_quota WHERE user_id=? AND day=?),0)';
  if (key) {
    ops.unshift(
      query(db, 'DELETE FROM idempotency WHERE user_id=? AND key=? AND expires_at<=?', user.id, key, now),
      query(
        db,
        'DELETE FROM idempotency WHERE rowid IN (SELECT rowid FROM idempotency WHERE expires_at<=? LIMIT 32)',
        now,
      ),
    );
    ops.push(
      query(
        db,
        `INSERT INTO idempotency(user_id,key,request_hash,result,expires_at)
      VALUES(?,?,?,json_set(?, '$.remaining', ${remaining}),?)`,
        user.id,
        key,
        hash,
        JSON.stringify(result),
        user.id,
        day(now),
        now + 86_400_000,
      ),
    );
  }
  ops.push(query(db, `SELECT ${remaining} AS remaining`, user.id, day(now)));
  try {
    const outcomes = await atomic(db, ops, now);
    return json(
      { ...result, remaining: outcomes.at(-1).results[0].remaining },
      writes[0].pending ? 202 : 200,
    );
  } catch (error) {
    if (key) {
      const old = await previousRequest(db, user.id, key, now, hash);
      if (old) return old;
    }
    throw error;
  }
}

export async function remove({ db, user, now }, listId) {
  const target = await first(db, 'SELECT author_id FROM share_lists WHERE id=?', listId);
  requireFound(target);
  requireAccess(target.author_id === user.id);
  await atomic(
    db,
    [
      query(
        db,
        `UPDATE share_lists SET status='removed',version=version+1,updated_at=?
      WHERE id=? AND status!='removed'`,
        now,
        listId,
      ),
      query(
        db,
        "UPDATE proposals SET status='obsolete',payload='{}' WHERE list_id=? AND status='pending'",
        listId,
      ),
      query(db, 'UPDATE reports SET resolved_at=? WHERE list_id=? AND resolved_at IS NULL', now, listId),
      query(db, 'DELETE FROM list_bodies WHERE list_id=?', listId),
    ],
    now,
  );
  return json({ ok: true });
}

export async function proposals({ db, user, adult }) {
  const result = await rows(
    db,
    `SELECT p.id,p.list_id AS listId,l.author_id AS authorId,
    p.submitter_id AS submitterId,p.expected_version AS expectedVersion,p.status,
    p.created_at AS createdAt,p.payload FROM proposals p JOIN share_lists l ON l.id=p.list_id
    WHERE (l.author_id=? OR p.submitter_id=?) AND p.status='pending'
    AND l.status='published' AND l.rule_version=? ${
      adult ? '' : "AND l.list_type!=3 AND json_extract(p.payload,'$.listType')!=3"
    }
    ORDER BY p.created_at DESC LIMIT 30`,
    user.id,
    user.id,
    ruleVersion,
  );
  return json({
    proposals: result.map(({ payload, ...meta }) => {
      const list = JSON.parse(payload);
      if (!adult) list.items = list.items.filter((i) => i.allAgeEligible);
      return { ...meta, list };
    }),
  });
}

export async function decide(ctx, proposalId, action) {
  const { db, user, now } = ctx;
  const proposal = await first(
    db,
    `SELECT p.*,l.author_id FROM proposals p JOIN share_lists l ON l.id=p.list_id
    WHERE p.id=? AND p.status='pending'`,
    proposalId,
  );
  requireFound(proposal);
  const withdraw = action === 'withdraw';
  const { list_id: listId, submitter_id: editor, author_id: owner } = proposal;
  requireAccess(user.id === (withdraw ? editor : owner));
  const ops = [
    assertWrite(db, "EXISTS (SELECT 1 FROM proposals WHERE id=? AND status='pending')", proposalId),
    query(db, "UPDATE proposals SET status=?,payload='{}' WHERE id=?", action, proposalId),
  ];
  if (action === 'approve') {
    const data = await classifyList(JSON.parse(proposal.payload));
    const write = await prepare(ctx, data, listId, proposal.expected_version, editor);
    ops.push(...write.changes);
    if (write.charge) ops.push(debit(db, editor, now, write.charge));
  } else {
    ops.push(
      query(
        db,
        "DELETE FROM idempotency WHERE user_id=? AND json_extract(result,'$.proposalId')=?",
        editor,
        proposalId,
      ),
    );
  }
  const message = { withdraw: '协作修改已撤回', approve: '协作修改已通过', reject: '协作修改未通过' }[action];
  ops.push(notification(db, withdraw ? owner : editor, 'update', message, listId, now, proposalId));
  await atomic(db, ops, now);
  return json({ ok: true });
}

export async function recalculate({ db, user, now }) {
  requireAccess(user.isAdmin);
  const stale = await rows(
    db,
    `SELECT l.*,b.body FROM share_lists l JOIN list_bodies b ON l.id=b.list_id
    WHERE l.rule_version!=? AND l.status!='removed' LIMIT 10`,
    ruleVersion,
  );
  for (const row of stale) {
    const data = await classifyList({ ...JSON.parse(row.summary), items: JSON.parse(row.body).items });
    await atomic(
      db,
      [
        ...updateStatements(db, row.id, row, data, now, undefined, { keepUpdatedAt: true }),
        query(
          db,
          "UPDATE proposals SET status='obsolete',payload='{}' WHERE list_id=? AND status='pending'",
          row.id,
        ),
        query(
          db,
          `INSERT INTO moderation(id,actor_id,list_id,action,reason,flags,created_at)
        VALUES(?,?,?,'recalculate',?,'{}',?)`,
          id(),
          user.id,
          row.id,
          '升级分级规则至版本 ' + ruleVersion,
          now,
        ),
      ],
      now,
    );
  }
  return json({ updated: stale.length });
}
