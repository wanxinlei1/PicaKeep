import {
  ApiError,
  assertWrite,
  atomic,
  check,
  day,
  digest,
  first,
  hex,
  id,
  json,
  query,
  randomHex,
  resetAt,
  text,
  utf8,
} from './common.mjs';
import { ruleVersion } from './rating.mjs';

export const adminIds = (env) => [
  ...new Set(
    (env.ADMIN_GITHUB_IDS || '')
      .split(',')
      .map((v) => v.trim())
      .filter((v) => /^[1-9]\d*$/.test(v)),
  ),
];

export function publicUser(row) {
  return {
    id: row.author_id || row.id,
    login: row.login,
    displayName: row.display_name,
    avatarUrl: row.avatar_url,
  };
}

export async function authenticate(ctx) {
  const match = /^Bearer ([0-9a-f]{64})$/i.exec(ctx.req.headers.get('Authorization') || '');
  if (match) {
    const hash = await digest(match[1]);
    const row = await first(
      ctx.db,
      `SELECT a.* FROM app_sessions s JOIN authors a ON a.id=s.user_id
      WHERE s.token_hash=? AND s.expires_at>?`,
      hash,
      ctx.now,
    );
    if (row) {
      ctx.sessionHash = hash;
      ctx.user = { ...publicUser(row), isAdmin: adminIds(ctx.env).includes(row.id) };
      return;
    }
  }
  throw new ApiError(401, 'unauthorized', '请先登录或重新登录');
}

export async function me({ db, user, now, adult }) {
  const showAll = adult ? 1 : 0;
  const { used, unread } = await first(
    db,
    `SELECT
    (SELECT used FROM daily_quota WHERE user_id=? AND day=?) AS used,
    (SELECT count(*) FROM notifications n
      LEFT JOIN share_lists l ON l.id=n.list_id
      WHERE n.user_id=? AND n.is_read=0
      AND (?=1 OR n.list_id IS NULL OR l.id IS NULL OR l.list_type!=3)) AS unread`,
    user.id,
    day(now),
    user.id,
    showAll,
  );
  const pendingReports = user.isAdmin
    ? (
        await first(
          db,
          `SELECT count(*) AS n FROM reports r
    JOIN share_lists l ON l.id=r.list_id WHERE r.resolved_at IS NULL AND l.status='published'
    AND l.rule_version=? ${adult ? '' : 'AND l.list_type IN (1,2)'}`,
          ruleVersion,
        )
      ).n
    : 0;
  return { user, remaining: 50 - (used || 0), resetAt: resetAt(now), unread, pendingReports };
}

async function github(ctx, path, params, token) {
  const headers = { Accept: 'application/json', 'User-Agent': 'PicaKeep-Share' };
  if (token) headers.Authorization = 'Bearer ' + token;
  const url = token ? 'https://api.github.com/user' : 'https://github.com/login/' + path;
  try {
    const response = await ctx.fetcher(url, {
      method: token ? 'GET' : 'POST',
      headers,
      redirect: 'error',
      signal: AbortSignal.timeout(12000),
      body: token ? undefined : new URLSearchParams({ client_id: ctx.env.GITHUB_CLIENT_ID, ...params }),
    });
    const result = await response.json();
    if (!response.ok && !(path === 'oauth/access_token' && response.status === 400 && result.error))
      throw new Error();
    return result;
  } catch {
    throw new ApiError(502, 'github_unavailable', 'GitHub 暂时不可用');
  }
}

// flowToken 是随机的单次会话凭证，不落库。索引和设备码加密密钥使用不同域，
// 泄露 D1 索引也不能解密设备码。每次只加密一个 device_code。
async function deviceKey(token) {
  const material = await crypto.subtle.digest('SHA-256', utf8.encode('device-key:' + token));
  return crypto.subtle.importKey('raw', material, 'AES-GCM', false, ['encrypt', 'decrypt']);
}
const unhex = (s) => Uint8Array.from(s.match(/../g), (value) => parseInt(value, 16));
const flowHash = (token) => digest('flow-index:' + token);

export async function start(ctx) {
  const { db, now, env } = ctx;
  check(env.GITHUB_CLIENT_ID, 503, 'not_configured', '服务端未配置 GitHub 登录');
  const data = await github(ctx, 'device/code', {});
  check(
    data.device_code &&
      data.user_code &&
      data.verification_uri === 'https://github.com/login/device' &&
      Number.isInteger(data.expires_in) &&
      data.expires_in > 0 &&
      Number.isInteger(data.interval) &&
      data.interval > 0,
    502,
    'device_unavailable',
    '暂时无法取得设备码，请重试',
  );
  const flowToken = randomHex();
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const cipher = await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv },
    await deviceKey(flowToken),
    utf8.encode(data.device_code),
  );
  await atomic(
    db,
    [
      query(db, 'DELETE FROM device_flows WHERE expires_at<=?', now),
      query(db, 'DELETE FROM app_sessions WHERE expires_at<=?', now),
      query(
        db,
        `INSERT INTO device_flows(token_hash,cipher,expires_at,interval_sec,next_poll_at)
      VALUES(?,?,?,?,?)`,
        await flowHash(flowToken),
        hex(iv) + hex(new Uint8Array(cipher)),
        now + data.expires_in * 1000,
        data.interval,
        now + data.interval * 1000,
      ),
    ],
    now,
  );
  return json({
    flowToken,
    userCode: data.user_code,
    verificationUri: data.verification_uri,
    expiresIn: data.expires_in,
    interval: data.interval,
  });
}

export async function poll(ctx) {
  const { body, db, now, env } = ctx;
  const token = text(body.flowToken, 64, true);
  check(/^[a-f0-9]{64}$/.test(token));
  const hash = await flowHash(token);
  const claim = id();
  const flow = await first(
    db,
    `UPDATE device_flows SET claim=?,next_poll_at=?+30000
    WHERE token_hash=? AND expires_at>? AND next_poll_at<=? RETURNING cipher,interval_sec`,
    claim,
    now,
    hash,
    now,
    now,
  );
  if (!flow) {
    const row = await first(
      db,
      `SELECT interval_sec FROM device_flows
      WHERE token_hash=? AND expires_at>?`,
      hash,
      now,
    );
    check(row, 410, 'expired', '设备码已过期或已使用');
    return json({ status: 'slow_down', interval: row.interval_sec }, 202);
  }
  const bytes = unhex(flow.cipher);
  const code = await crypto.subtle.decrypt(
    { name: 'AES-GCM', iv: bytes.slice(0, 12) },
    await deviceKey(token),
    bytes.slice(12),
  );
  const result = await github(ctx, 'oauth/access_token', {
    grant_type: 'urn:ietf:params:oauth:grant-type:device_code',
    device_code: new TextDecoder().decode(code),
  });
  if (['authorization_pending', 'slow_down'].includes(result.error)) {
    const interval =
      result.error === 'slow_down'
        ? Math.max(flow.interval_sec + 5, Number(result.interval) || 0)
        : flow.interval_sec;
    await query(
      db,
      `UPDATE device_flows SET claim=NULL,next_poll_at=?,interval_sec=?
      WHERE token_hash=? AND claim=?`,
      now + interval * 1000,
      interval,
      hash,
      claim,
    ).run();
    return json({ status: result.error, interval }, 202);
  }
  if (!result.access_token) {
    await query(db, 'DELETE FROM device_flows WHERE token_hash=? AND claim=?', hash, claim).run();
    if (result.error === 'access_denied') throw new ApiError(403, 'access_denied', '已拒绝授权');
    throw new ApiError(410, 'expired', '登录未成功，请重新获取设备码');
  }
  const profile = await github(ctx, 'user', null, result.access_token);
  check(Number.isSafeInteger(profile.id) && profile.id > 0 && profile.login, 502, 'profile', '未能获取账号');
  const user = {
    id: String(profile.id),
    login: profile.login,
    displayName: profile.name || profile.login,
    avatarUrl: profile.avatar_url || '',
    isAdmin: adminIds(env).includes(String(profile.id)),
  };
  const sessionToken = randomHex();
  const expiresAt = now + 12 * 3_600_000;
  await atomic(
    db,
    [
      assertWrite(
        db,
        'EXISTS (SELECT 1 FROM device_flows WHERE token_hash=? AND claim=? AND expires_at>?)',
        hash,
        claim,
        ctx.clock(),
      ),
      query(db, 'DELETE FROM device_flows WHERE token_hash=?', hash),
      query(
        db,
        `INSERT INTO authors(id,login,display_name,avatar_url,updated_at) VALUES (?,?,?,?,?)
      ON CONFLICT(id) DO UPDATE SET login=excluded.login,display_name=excluded.display_name,
      avatar_url=excluded.avatar_url,updated_at=excluded.updated_at`,
        user.id,
        user.login,
        user.displayName,
        user.avatarUrl,
        now,
      ),
      query(
        db,
        'INSERT INTO app_sessions(token_hash,user_id,expires_at) VALUES (?,?,?)',
        await digest(sessionToken),
        user.id,
        expiresAt,
      ),
    ],
    now,
  );
  return json({ sessionToken, expiresAt, ...(await me({ ...ctx, user })) });
}
