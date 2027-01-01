import { ApiError, check, json, query, readBody } from './common.mjs';
import { authenticate, me, poll, start } from './auth.mjs';
import { decide, proposals, publish, recalculate, remove } from './publish.mjs';
import { author, cacheable, detail, lists, privateDetail } from './read.mjs';
import { moderate, notifications, react, readNotifications, report, reports, state } from './social.mjs';

async function route(ctx) {
  const { req, url, db } = ctx;
  check(url.pathname.startsWith('/api/v1/'), 404, 'not_found', '接口不存在');
  const path = url.pathname.slice('/api/v1'.length);
  const tier = url.searchParams.get('tier') || 'all_age';
  check(tier === 'all_age' || tier === 'r18');
  ctx.adult = tier === 'r18';
  const match = (pattern) => path.match(pattern);
  let parts;
  if (req.method === 'GET') {
    if (path === '/lists') return cacheable(ctx, () => lists(ctx));
    if ((parts = match(/^\/lists\/([\w-]+)$/))) return cacheable(ctx, () => detail(ctx, parts[1]));
    if ((parts = match(/^\/authors\/(\d+)$/))) return cacheable(ctx, () => author(ctx, parts[1]));
  }
  if (req.method === 'POST') {
    if (path === '/auth/github/device/start') return start(ctx);
    if (path === '/auth/github/device/poll') {
      ctx.body = await readBody(req, 1024);
      return poll(ctx);
    }
  }
  await authenticate(ctx);
  if (req.method === 'GET') {
    if (path === '/me') return json(await me(ctx));
    if (path === '/me/lists') return json(await lists(ctx, true));
    if (path === '/me/notifications') return notifications(ctx);
    if (path === '/me/proposals') return proposals(ctx);
    if (path === '/admin/reports') return reports(ctx);
    if ((parts = match(/^\/me\/lists\/([\w-]+)\/state$/))) return state(ctx, parts[1]);
    if ((parts = match(/^\/me\/lists\/([\w-]+)$/))) return json(await privateDetail(ctx, parts[1]));
  }
  if (req.method === 'DELETE' && (parts = match(/^\/lists\/([\w-]+)$/))) return remove(ctx, parts[1]);

  if (req.method === 'POST' || req.method === 'PUT') {
    ctx.body = await readBody(req);
    if (req.method === 'POST') {
      if (path === '/auth/logout') {
        await query(db, 'DELETE FROM app_sessions WHERE token_hash=?', ctx.sessionHash).run();
        return json({ ok: true });
      }
      if (path === '/lists') return publish(ctx);
      if (path === '/lists/batch') return publish(ctx, null, true);
      if (path === '/me/notifications/read') return readNotifications(ctx);
      if (path === '/admin/recalculate') return recalculate(ctx);
      if ((parts = match(/^\/lists\/([\w-]+)\/report$/))) return report(ctx, parts[1]);
      if ((parts = match(/^\/admin\/lists\/([\w-]+)$/))) return moderate(ctx, parts[1]);
      if ((parts = match(/^\/proposals\/([\w-]+)\/(approve|reject|withdraw)$/)))
        return decide(ctx, parts[1], parts[2]);
    } else {
      if ((parts = match(/^\/lists\/([\w-]+)$/))) return publish(ctx, parts[1]);
      if ((parts = match(/^\/lists\/([\w-]+)\/(like|save|recent)$/))) return react(ctx, parts[1], parts[2]);
    }
  }
  throw new ApiError(404, 'not_found', '接口不存在');
}

export function makeWorker(fetcher, clock = Date.now) {
  return {
    async fetch(req, env, execution) {
      try {
        return await route({
          req,
          url: new URL(req.url),
          env,
          db: env.DB,
          execution,
          fetcher,
          clock,
          now: clock(),
        });
      } catch (error) {
        if (error instanceof ApiError) return json({ error: error.data }, error.status);
        // 不输出 SQL、请求体、认证头、设备码或上游响应。
        return json({ error: { code: 'internal', message: '服务暂时不可用，请稍后重试' } }, 500);
      }
    },
  };
}

export default makeWorker((url, options) => fetch(url, options));
