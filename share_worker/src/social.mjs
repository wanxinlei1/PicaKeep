import {
  assertWrite,
  atomic,
  check,
  first,
  id,
  json,
  notification,
  query,
  requireAccess,
  requireFound,
  rows,
  text,
} from './common.mjs';
import { adminIds } from './auth.mjs';
import { fields, joinAuthor, view, visible } from './read.mjs';
import { ruleVersion } from './rating.mjs';

export async function state({ db, user, adult }, listId) {
  const row = await first(
    db,
    `SELECT
    EXISTS(SELECT 1 FROM reactions WHERE list_id=l.id AND user_id=? AND kind='like') AS liked,
    EXISTS(SELECT 1 FROM reactions WHERE list_id=l.id AND user_id=? AND kind='save') AS saved
    FROM share_lists l WHERE l.id=? AND ${visible(adult)}`,
    user.id,
    user.id,
    listId,
  );
  requireFound(row);
  return json({ liked: !!row.liked, saved: !!row.saved });
}

export async function react({ db, user, now, body, adult }, listId, kind) {
  check(typeof body.value === 'boolean');
  if (!body.value) {
    await query(
      db,
      'DELETE FROM reactions WHERE user_id=? AND kind=? AND list_id=?',
      user.id,
      kind,
      listId,
    ).run();
  } else {
    const target = await first(
      db,
      `SELECT 1 AS ok FROM share_lists l WHERE l.id=? AND ${visible(adult)}`,
      listId,
    );
    requireFound(target);
    const ops = [
      assertWrite(db, `EXISTS(SELECT 1 FROM share_lists l WHERE id=? AND ${visible(adult)})`, listId),
      query(
        db,
        `INSERT INTO reactions(user_id,kind,list_id,created_at) VALUES(?,?,?,?)
        ON CONFLICT(user_id,kind,list_id) DO UPDATE SET created_at=excluded.created_at`,
        user.id,
        kind,
        listId,
        now,
      ),
    ];
    if (kind === 'recent') {
      ops.push(
        query(
          db,
          `DELETE FROM reactions WHERE user_id=? AND kind='recent' AND list_id NOT IN
        (SELECT list_id FROM reactions WHERE user_id=? AND kind='recent' ORDER BY created_at DESC,list_id DESC LIMIT 5)`,
          user.id,
          user.id,
        ),
      );
    }
    await atomic(db, ops, now);
  }
  return json({ ok: true });
}

export async function notifications({ db, user, adult }) {
  const showAll = adult ? 1 : 0;
  const items = await rows(
    db,
    `SELECT n.id,n.kind,n.message,n.list_id AS listId,n.proposal_id AS proposalId,
    n.created_at AS createdAt,n.is_read FROM notifications n
    LEFT JOIN share_lists l ON l.id=n.list_id
    WHERE n.user_id=? AND (?=1 OR n.list_id IS NULL OR l.id IS NULL OR l.list_type!=3)
    ORDER BY n.created_at DESC,n.id DESC LIMIT 100`,
    user.id,
    showAll,
  );
  const { unread } = await first(
    db,
    `SELECT count(*) AS unread FROM notifications n
    LEFT JOIN share_lists l ON l.id=n.list_id
    WHERE n.user_id=? AND n.is_read=0 AND (?=1 OR n.list_id IS NULL OR l.id IS NULL OR l.list_type!=3)`,
    user.id,
    showAll,
  );
  return json({ unread, notifications: items.map(({ is_read, ...item }) => ({ ...item, read: !!is_read })) });
}

export async function readNotifications({ db, user, body, adult }) {
  const showAll = adult ? 1 : 0;
  const identifier = 'id' in body ? text(body.id, 64, true) : null;
  await query(
    db,
    `UPDATE notifications SET is_read=1
    WHERE user_id=? AND is_read=0 AND (? IS NULL OR id=?)
    AND (?=1 OR list_id IS NULL OR NOT EXISTS (
      SELECT 1 FROM share_lists l WHERE l.id=notifications.list_id AND l.list_type=3
    ))`,
    user.id,
    identifier,
    identifier,
    showAll,
  ).run();
  return json({ ok: true });
}

export async function report({ db, user, env, now, body, adult }, listId) {
  const reason = text(body.reason, 500, true, true);
  const row = await first(
    db,
    `SELECT author_id FROM share_lists l WHERE l.id=? AND ${visible(adult)}`,
    listId,
  );
  requireFound(row);
  requireAccess(row.author_id !== user.id);
  const ops = [
    assertWrite(db, `EXISTS(SELECT 1 FROM share_lists l WHERE l.id=? AND ${visible(adult)})`, listId),
    query(
      db,
      'INSERT INTO reports(id,reporter_id,list_id,reason,created_at) VALUES(?,?,?,?,?)',
      id(),
      user.id,
      listId,
      reason,
      now,
    ),
  ];
  // 只通知已经登录过的管理员。未登录过的管理员首次登录仍可查询全部待处理举报。
  ops.push(
    query(
      db,
      `INSERT INTO notifications(id,user_id,kind,message,list_id,created_at)
    SELECT lower(hex(randomblob(16))),id,'moderation','收到一条新举报',?,? FROM authors
      WHERE id IN (SELECT value FROM json_each(?)) AND id!=?`,
      listId,
      now,
      JSON.stringify(adminIds(env)),
      user.id,
    ),
  );
  await atomic(db, ops, now);
  return json({ ok: true });
}

export async function reports({ db, user, adult }) {
  requireAccess(user.isAdmin);
  const reports = await rows(
    db,
    `SELECT r.id,r.list_id AS listId,r.reason,r.created_at AS createdAt,
    json_extract(l.summary,'$.title') AS title FROM reports r JOIN share_lists l ON l.id=r.list_id
    WHERE r.resolved_at IS NULL AND ${visible(adult)} ORDER BY r.created_at LIMIT 100`,
  );
  const hidden = await rows(
    db,
    `SELECT ${fields} FROM share_lists l ${joinAuthor}
    WHERE l.status='hidden' AND l.rule_version=? ${adult ? '' : 'AND l.list_type IN (1,2)'}
    ORDER BY l.updated_at DESC LIMIT 100`,
    ruleVersion,
  );
  return json({ reports, hidden: hidden.map((row) => view(row, adult)) });
}

export async function moderate({ db, user, now, body }, listId) {
  requireAccess(user.isAdmin);
  const { action } = body;
  check(['notice', 'hide', 'restore', 'dismiss', 'feature'].includes(action));
  const reason = text(body.reason, 500, true, true);
  const row = await first(db, `SELECT * FROM share_lists WHERE id=? AND status!='removed'`, listId);
  requireFound(row);
  check((action === 'restore') === (row.status === 'hidden'), 409, 'status', '清单状态已更改');
  const pinned = body.pinned ?? !!row.pinned;
  const recommended = body.recommended ?? !!row.recommended;
  check(typeof pinned === 'boolean' && typeof recommended === 'boolean');
  const ops = [
    assertWrite(
      db,
      'EXISTS(SELECT 1 FROM share_lists WHERE id=? AND version=? AND status=?)',
      listId,
      row.version,
      row.status,
    ),
    query(
      db,
      `INSERT INTO moderation(id,actor_id,list_id,action,reason,flags,created_at)
      VALUES(?,?,?,?,?,?,?)`,
      id(),
      user.id,
      listId,
      action,
      reason,
      JSON.stringify({ pinned, recommended, reportId: action === 'dismiss' ? body.reportId : null }),
      now,
    ),
  ];
  if (action === 'dismiss') {
    const reportId = text(body.reportId, 64, true);
    ops.push(
      assertWrite(
        db,
        'EXISTS(SELECT 1 FROM reports WHERE id=? AND list_id=? AND resolved_at IS NULL)',
        reportId,
        listId,
      ),
    );
    ops.push(query(db, 'UPDATE reports SET resolved_at=? WHERE id=?', now, reportId));
  } else {
    const status = action === 'hide' ? 'hidden' : 'published';
    ops.push(
      query(
        db,
        'UPDATE share_lists SET status=?,pinned=?,recommended=? WHERE id=?',
        status,
        +pinned,
        +recommended,
        listId,
      ),
    );
    if (action === 'hide') {
      ops.push(
        query(db, 'UPDATE reports SET resolved_at=? WHERE list_id=? AND resolved_at IS NULL', now, listId),
      );
    }
    if (action !== 'feature') {
      const actionText = { notice: '请整改清单', hide: '清单已隐藏', restore: '清单已恢复显示' }[action];
      ops.push(notification(db, row.author_id, 'moderation', actionText + '，原因是' + reason, listId, now));
    }
  }
  await atomic(db, ops, now);
  return json({ ok: true });
}
