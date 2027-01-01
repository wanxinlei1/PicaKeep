export class ApiError extends Error {
  constructor(status, code, message, info = {}) {
    super(message);
    this.status = status;
    this.data = { code, message, ...info };
  }
}

export function check(ok, status = 400, code = 'invalid', message = '请检查请求内容') {
  if (!ok) throw new ApiError(status, code, message);
}

export const requireAccess = (ok) => check(ok, 403, 'forbidden', '没有权限');
export const requireFound = (ok) => check(ok, 404, 'not_found', '内容不可用');
export const requireVersion = (ok) => check(ok, 412, 'version', '版本已变化，请刷新后再试');
export const query = (db, sql, ...args) => (args.length ? db.prepare(sql).bind(...args) : db.prepare(sql));
export const rows = async (db, sql, ...args) => (await query(db, sql, ...args).all()).results;
export const first = (db, sql, ...args) => query(db, sql, ...args).first();
export const utf8 = new TextEncoder();
export const randomHex = (size = 32) => hex(crypto.getRandomValues(new Uint8Array(size)));
export const hex = (bytes) => Array.from(bytes, (x) => x.toString(16).padStart(2, '0')).join('');
export const digest = async (s) => hex(new Uint8Array(await crypto.subtle.digest('SHA-256', utf8.encode(s))));
export const id = () => crypto.randomUUID();
export const json = (data, status = 200) =>
  Response.json(data, {
    status,
    headers: { 'Cache-Control': 'private, no-store', 'X-Content-Type-Options': 'nosniff' },
  });

export function validateObject(data) {
  check(data && typeof data === 'object' && !Array.isArray(data));
  return data;
}

export function text(value, n, required = false, multiline = false) {
  value ??= '';
  check(typeof value === 'string');
  const clean = value.trim();
  check((!required || clean) && [...clean].length <= n);
  check(!(multiline ? /[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/u : /\p{Cc}/u).test(value));
  return clean;
}

// 先限制实际字节数，再 JSON 解码，避免无长度的分块请求绕过上限。
export async function readBody(req, max = 1_500_000) {
  const reject = () => check(false, 413, 'too_large', '请求内容过大');
  if (Number(req.headers.get('content-length')) > max) reject();
  if (!req.body) return {};
  const reader = req.body.getReader();
  const decoder = new TextDecoder('utf-8', { fatal: true });
  let count = 0;
  let raw = '';
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if ((count += value.byteLength) > max) {
        await reader.cancel();
        reject();
      }
      raw += decoder.decode(value, { stream: true });
    }
    raw += decoder.decode();
    return validateObject(raw ? JSON.parse(raw) : {});
  } catch (error) {
    if (error instanceof ApiError) throw error;
    throw new ApiError(400, 'invalid_json', 'JSON 格式错误');
  }
}

export const day = (now) => Math.floor((now + 28_800_000) / 86_400_000);
export const resetAt = (now) => (day(now) + 1) * 86_400_000 - 28_800_000;

export function assertWrite(db, condition, ...args) {
  // D1 batch 中谓词为假时主动触发 CHECK，保证原子回滚，不保留断言行。
  return query(db, `INSERT INTO write_guard(ok) SELECT 0 WHERE NOT coalesce((${condition}),0)`, ...args);
}

export async function atomic(db, statements, now) {
  try {
    return await db.batch(statements);
  } catch (error) {
    const message = String(error?.message) + String(error?.cause);
    if (message.includes('daily_cap')) {
      throw new ApiError(429, 'quota', '今日额度已用完或不足', { resetAt: resetAt(now) });
    }
    if (message.includes('write_version')) requireVersion(false);
    if (message.includes('UNIQUE constraint failed')) {
      throw new ApiError(409, 'conflict', '重复操作或记录已变化');
    }
    throw error;
  }
}

export const notification = (db, user, kind, message, listId, now, proposalId = null) =>
  query(
    db,
    `INSERT INTO notifications(id,user_id,kind,message,list_id,created_at,proposal_id)
    VALUES(?,?,?,?,?,?,?)`,
    id(),
    user,
    kind,
    message,
    listId,
    now,
    proposalId,
  );
