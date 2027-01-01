import { check, digest, first, json, requireFound, rows, text } from './common.mjs';
import { publicUser } from './auth.mjs';
import { ruleVersion } from './rating.mjs';

export const joinAuthor = 'JOIN authors a ON l.author_id=a.id';
export const fields = 'l.*,a.login,a.display_name,a.avatar_url';
export const visible = (adult) =>
  `l.status='published' AND l.rule_version=${ruleVersion}` + (adult ? '' : ' AND l.list_type IN (1,2)');

export function view(row, adult) {
  const { safeCover, ...info } = JSON.parse(row.summary);
  // 不能通过数量、封面或者详情顺序推断被过滤条目。
  if (!adult) {
    info.coverRef = safeCover;
    info.totalCount = info.allAgeCount;
  }
  return {
    ...info,
    id: row.id,
    author: publicUser(row),
    status: row.status,
    version: row.version,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
    likes: row.likes,
    pinned: !!row.pinned,
    recommended: !!row.recommended,
  };
}

export async function detail({ db, adult }, listId) {
  const row = await first(
    db,
    `SELECT ${fields},b.body FROM share_lists l ${joinAuthor}
    JOIN list_bodies b ON b.list_id=l.id WHERE l.id=? AND ${visible(adult)}`,
    listId,
  );
  requireFound(row);
  const items = JSON.parse(row.body).items;
  return { ...view(row, adult), items: adult ? items : items.filter((i) => i.allAgeEligible) };
}

export async function privateDetail({ db, adult, user }, listId) {
  const row = await first(
    db,
    `SELECT ${fields},b.body FROM share_lists l ${joinAuthor}
    JOIN list_bodies b ON b.list_id=l.id WHERE l.id=? AND l.rule_version=?`,
    listId,
    ruleVersion,
  );
  const allowed =
    row &&
    row.status !== 'removed' &&
    (adult || row.list_type !== 3) &&
    (row.status === 'published' ||
      (row.status === 'hidden' && (row.author_id === user.id || user.isAdmin)));
  requireFound(allowed);
  const items = JSON.parse(row.body).items;
  return { ...view(row, adult), items: adult ? items : items.filter((i) => i.allAgeEligible) };
}

export async function author({ db }, userId) {
  const row = await first(db, 'SELECT * FROM authors WHERE id=?', userId);
  requireFound(row);
  return { user: publicUser(row) };
}

function parseCursor(value) {
  if (!value) return null;
  try {
    const parsed = JSON.parse(atob(value.replaceAll('-', '+').replaceAll('_', '/')));
    check(
      Array.isArray(parsed) &&
        parsed.length === 5 &&
        parsed.slice(0, 4).every(Number.isSafeInteger) &&
        typeof parsed[4] === 'string' &&
        parsed[4].length <= 64,
    );
    return parsed;
  } catch {
    check(false, 400, 'cursor', '分页游标无效');
  }
}

export async function lists({ db, adult, url, user, now }, mine = false) {
  const p = url.searchParams;
  const kind = mine ? p.get('kind') || 'mine' : '';
  const sort = p.get('sort') || 'latest';
  const section = p.get('section') || 'hot';
  const limit = kind === 'recent' ? 5 : Number(p.get('limit') || 20);
  check(Number.isInteger(limit) && limit >= 1 && limit <= 50);
  check(['latest', 'month', 'random', 'hot'].includes(sort));
  check(['hot', 'comiket', 'artist', 'category', 'public'].includes(section));
  check(['', 'mine', 'saved', 'recent'].includes(kind));
  let join = '';
  const conditions = [
    mine && kind === 'mine'
      ? `l.status IN ('published','hidden') AND l.rule_version=${ruleVersion}` +
        (adult ? '' : ' AND l.list_type IN (1,2)')
      : visible(adult),
  ];
  const args = [];
  if (mine) {
    if (kind === 'mine') conditions.push('l.author_id=?');
    else {
      join = 'JOIN reactions r ON l.id=r.list_id';
      conditions.push('r.user_id=? AND r.kind=?');
    }
    args.push(user.id);
    if (join) args.push(kind === 'saved' ? 'save' : 'recent');
  }
  const q = text(p.get('q'), 120);
  if (q) {
    conditions.push(`(l.id=? OR instr(lower(a.display_name),lower(?)) OR instr(lower(a.login),lower(?))
      OR instr(lower(json_extract(l.summary,'$.title')),lower(?)) OR
      instr(lower(json_extract(l.summary,'$.description')),lower(?)) OR
      EXISTS(SELECT 1 FROM json_each(l.summary,'$.themeTags') WHERE instr(lower(value),lower(?))))`);
    args.push(q, q, q, q, q, q);
  }
  if (p.get('authorId')) {
    conditions.push('l.author_id=?');
    args.push(text(p.get('authorId'), 64));
  }
  if (section === 'comiket') conditions.push("json_extract(l.summary,'$.comiket') IS NOT NULL");
  if (section === 'public')
    conditions.push("json_extract(l.summary,'$.permission') IN ('public','semiPublic')");
  if (section === 'category') conditions.push("json_array_length(l.summary,'$.themeTags')>0");
  if (section === 'artist') conditions.push(adult ? 'l.has_artist=1' : 'l.safe_artist=1');
  if (p.get('artist')) {
    conditions.push(
      `l.id IN (SELECT list_id FROM list_artists WHERE artist=? ${adult ? '' : 'AND eligible=1'})`,
    );
    args.push(text(p.get('artist'), 256, true));
  }
  if (p.get('comiket')) {
    const event = Number(p.get('comiket'));
    check(Number.isInteger(event) && event >= 1 && event <= 300);
    conditions.push("json_extract(l.summary,'$.comiket')=?");
    args.push(event);
  }
  if (p.get('tag')) {
    conditions.push("EXISTS(SELECT 1 FROM json_each(l.summary,'$.themeTags') WHERE value=?)");
    args.push(text(p.get('tag'), 64));
  }

  // 预存随机权重，按小时轮换种子并带入游标，翻页不使用 OFFSET 或 ORDER BY random()。
  const cursor = parseCursor(p.get('cursor'));
  const seed = cursor ? cursor[0] : Math.floor(now / 3_600_000);
  check(seed >= 0 && seed <= 4294967295);
  let rank = 'l.updated_at';
  if (join) rank = 'r.created_at';
  else if (sort === 'random') rank = `((l.shuffle * ${(seed % 65535) * 2 + 3}) % 2147483647)`;
  else if (sort === 'month' || sort === 'hot') {
    rank = 'l.likes';
    if (sort === 'month') {
      conditions.push('l.updated_at>=?');
      args.push(now - 30 * 86_400_000);
    }
  }
  const pin = mine ? '(0+0)' : 'l.pinned';
  const promote = mine ? '(0+0)' : 'l.recommended';
  if (cursor) {
    conditions.push(`(${pin},${promote},${rank},l.id)<(?,?,?,?)`);
    args.push(...cursor.slice(1));
  }
  const found = await rows(
    db,
    `SELECT ${fields},${rank} AS rank FROM share_lists l ${joinAuthor} ${join}
    WHERE ${conditions.join(' AND ')} ORDER BY ${pin} DESC,${promote} DESC,rank DESC,l.id DESC LIMIT ?`,
    ...args,
    limit + 1,
  );
  const last = found[limit - 1];
  let nextCursor = null;
  if (found.length > limit && kind !== 'recent') {
    nextCursor = btoa(
      JSON.stringify([seed, mine ? 0 : last.pinned, mine ? 0 : last.recommended, last.rank, last.id]),
    )
      .replaceAll('+', '-')
      .replaceAll('/', '_')
      .replaceAll('=', '');
  }
  return { lists: found.slice(0, limit).map((row) => view(row, adult)), nextCursor };
}

// Cloudflare Cache API 只收无凭据的公开 GET。缓存键含完整 URL 与分级词表版本。
export async function cacheable(ctx, loader) {
  const { req, execution, url } = ctx;
  if (req.headers.has('Authorization') || req.headers.has('Cookie')) return json(await loader());
  const cache = globalThis.caches?.default;
  const key = new URL(url);
  key.searchParams.set('_rules', String(ruleVersion));
  if (cache) {
    // 同一版本的边缘命中只读这一行。跨节点的隐藏、更新和点赞都在提交时切换键。
    const revision = await first(ctx.db, 'SELECT version FROM public_revision WHERE id=1');
    key.searchParams.set('_rev', String(revision?.version ?? 0));
  }
  let response;
  if (cache && !/no-cache|max-age=0/i.test(req.headers.get('Cache-Control') || '')) {
    try {
      response = await cache.match(key.toString());
    } catch {
      /* 缓存故障不阻塞源站 */
    }
  }
  if (!response) {
    const data = JSON.stringify(await loader());
    response = new Response(data, {
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'public, max-age=30',
        'X-Content-Type-Options': 'nosniff',
        ETag: '"' + (await digest(data)) + '"',
      },
    });
    if (cache && execution?.waitUntil) {
      execution.waitUntil(cache.put(key.toString(), response.clone()).catch(() => {}));
    }
  }
  // 仅边缘内部使用 30 秒 TTL。浏览器或中间代理再次请求必须向 Worker 验证版本。
  response = new Response(response.body, response);
  response.headers.set('Cache-Control', 'public, max-age=0, must-revalidate');
  if (req.headers.get('If-None-Match') === response.headers.get('ETag')) {
    return new Response(null, {
      status: 304,
      headers: {
        ETag: response.headers.get('ETag'),
        'Cache-Control': response.headers.get('Cache-Control'),
      },
    });
  }
  return response;
}
