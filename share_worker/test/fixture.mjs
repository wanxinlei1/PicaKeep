// 供 Flutter 端本机集成测试。不会连接 GitHub 或使用已有 Cloudflare 账号、D1 数据。
// 启动时只输出一行 JSON。向 stdin 写入 stop 加换行，或关闭管道以释放本机端口。
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';
import { build } from 'esbuild';
import { Miniflare, convertV4MiniflareOptions } from 'miniflare';
import { database } from './helpers.mjs';

const path = fileURLToPath(new URL('..', import.meta.url));
// 将唯一的外部请求入口替换成进程内固定响应。其余路由、鉴权、加密与数据库均走真实实现。
const bundle = await build({
  stdin: {
    contents: `
  import {makeWorker} from './src/index.mjs';
  export default makeWorker(async (url,options)=>{
    switch(url) {
      case 'https://github.com/login/device/code':
        return Response.json({device_code:'fixture-only',user_code:'TEST-ONLY',
            verification_uri:'https://github.com/login/device',expires_in:90,interval:1});
      case 'https://github.com/login/oauth/access_token':
        if(options.body.get('device_code')!=='fixture-only') throw new Error('unexpected code');
        return Response.json({access_token:'fixture-only'});
      case 'https://api.github.com/user':
        if(options.headers.Authorization!=='Bearer fixture-only') throw new Error('unexpected token');
        return Response.json({id:3,login:'fixture',name:'本机验收',avatar_url:''});
      default: throw new Error('external access denied');
    }
  });
`,
    resolveDir: path,
  },
  write: false,
  bundle: true,
  format: 'esm',
  target: 'es2022',
});

const worker = new Miniflare(
  convertV4MiniflareOptions({
    host: '127.0.0.1',
    port: 0,
    d1Persist: false,
    cachePersist: false,
    workers: [
      {
        name: 'plaza',
        script: bundle.outputFiles[0].text,
        modules: true,
        compatibilityDate: '2026-06-01',
        d1Databases: ['DB'],
        bindings: { ADMIN_GITHUB_IDS: '3', GITHUB_CLIENT_ID: 'fixture' },
      },
    ],
  }),
);
const commands = createInterface({ input: process.stdin, terminal: false });
try {
  const db = await worker.getD1Database('DB');
  const local = database().sqlite;
  const schema = local.prepare('SELECT sql FROM sqlite_schema WHERE sql IS NOT NULL ORDER BY rowid').all();
  local.close();
  await db.batch(schema.map((r) => db.prepare(r.sql)));
  const address = await worker.ready;
  if (address.hostname !== '127.0.0.1') throw new Error('fixture expects loopback only');
  console.log(JSON.stringify({ endpoint: address.origin }));
  for await (const line of commands) if (line.trim() === 'stop') break;
} finally {
  commands.close();
  await worker.dispose();
}
