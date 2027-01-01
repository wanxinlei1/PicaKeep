import assert from 'node:assert/strict';
import test from 'node:test';
import { setup } from './helpers.mjs';

const start = '/auth/github/device/start';
const poll = '/auth/github/device/poll';
const device = {
  device_code: 'only-device-code',
  user_code: 'TEST-CODE',
  verification_uri: 'https://github.com/login/device',
  expires_in: 900,
  interval: 5,
};
const profile = { id: 7, login: 'test', name: null, avatar_url: '', email: 'never-return' };
const fakeToken = 'only-upstream-token';

test('设备流等候和降频、一次性完成、会话与 GitHub 令牌分离、主动注销', async (t) => {
  const requests = [];
  const results = [
    device,
    { error: 'authorization_pending' },
    { error: 'slow_down', interval: 10 },
    { access_token: fakeToken },
    profile,
  ];
  const { post, call, sqlite, clock } = await setup(t, async (url, options) => {
    requests.push({ url, options });
    return Response.json(results.shift());
  });
  const open = await post(start, {});
  assert.equal(open.userCode, 'TEST-CODE');
  assert.equal(open.device_code, undefined);
  assert.equal(requests[0].options.body.get('scope'), null);
  assert.equal(
    JSON.stringify(sqlite.prepare('SELECT * FROM device_flows').all()).includes(device.device_code),
    false,
  );
  const body = { flowToken: open.flowToken };
  const wait = () => post(poll, body, null, 202);
  assert.equal((await wait()).status, 'slow_down');
  assert.equal(requests.length, 1);
  clock.now += 5000;
  assert.equal((await wait()).status, 'authorization_pending');
  clock.now += 5000;
  assert.equal((await wait()).interval, 10);
  clock.now += 5000;
  assert.equal((await wait()).interval, 10);
  assert.equal(requests.length, 3);
  clock.now += 5000;
  const login = await post(poll, body);
  assert.equal(requests[1].options.body.get('device_code'), device.device_code);
  assert.equal(requests.at(-1).options.headers.Authorization, 'Bearer ' + fakeToken);
  assert.equal(login.user.id, '7');
  assert.equal(login.user.displayName, 'test');
  assert.equal(login.user.email, undefined);
  assert.equal(login.expiresAt - clock.now, 12 * 3600000);
  assert.ok(!JSON.stringify(login).includes(fakeToken));
  assert.ok(!JSON.stringify(sqlite.prepare('SELECT * FROM app_sessions').all()).includes(login.sessionToken));
  await post(poll, body, null, 410);
  assert.equal((await call('/me', { as: login.sessionToken })).user.id, '7');
  await post('/auth/logout', {}, login.sessionToken);
  await call('/me', { as: login.sessionToken, status: 401 });
});

test('设备码拒绝和过期后不可再次换会话', async (t) => {
  const { post, clock } = await setup(t, async (url) =>
    Response.json(url.endsWith('/device/code') ? device : { error: 'access_denied' }),
  );
  const a = await post(start, {});
  clock.now += 5000;
  await post(poll, a, null, 403);
  await post(poll, a, null, 410);
  const b = await post(start, {});
  clock.now += 901000;
  await post(poll, b, null, 410);
});

test('并行轮询最多发一个会话；会话到期后无法访问', async (t) => {
  const results = [device, { access_token: fakeToken }, profile];
  const { post, call, clock, sqlite } = await setup(t, async () => Response.json(results.shift()));
  const a = await post(start, {});
  clock.now += 5000;
  const attempts = await Promise.allSettled([post(poll, a), post(poll, a)]);
  const success = attempts.filter((i) => i.status === 'fulfilled');
  assert.equal(success.length, 1);
  assert.equal(sqlite.prepare("SELECT count(*) AS n FROM app_sessions WHERE user_id='7'").get().n, 1);
  const { sessionToken, expiresAt } = success[0].value;
  clock.now = expiresAt;
  await call('/me', { as: sessionToken, status: 401 });
});

test('失败时不输出上游内容，未配置应用或未登录不能写', async (t) => {
  const { post, env, call } = await setup(t, async () => {
    throw new Error('sensitive');
  });
  const failure = await post(start, {}, null, 502);
  assert.ok(!JSON.stringify(failure).includes('sensitive'));
  env.GITHUB_CLIENT_ID = '';
  await post(start, {}, null, 503);
  await post('/lists', {}, null, 401);
  await call('/me', { status: 401 });
  await call('/lists');
});
