# PicaKeep 分享清单服务

本目录是独立的 Cloudflare Worker 和 D1 数据库。客户端配置服务根地址，路径、JSON 字段和错误约定见 [api.md](api.md)。本机阅读器的局域网服务无需开放到公网。

## 本地验证

在本目录使用 Node.js 24 和 npm。首次准备需要下载开发依赖。日常验证无需 GitHub 或 Cloudflare 账号。

```sh
npm ci
npm test
npm run test:worker
npm run db:local
npm run dev
```

- `npm test` 通过 Node 内置 SQLite 和同一份 D1 迁移，验证设备流状态机、分级、权限、版本、额度、幂等、分区、审批、举报、收藏和通知。GitHub 只使用测试响应。
- `npm run test:worker` 用本机 workerd、Miniflare D1 和独立的测试账号验证完整请求路径，退出后自动释放运行时。
- `npm run db:local` 将迁移应用到本机开发库。`npm run dev` 仅监听 127.0.0.1。没有配置 GitHub 应用时仍可读公开接口，登录会返回明确的 503。
- Flutter 集成测试可启动 `node test/fixture.mjs`。该进程单独使用临时 D1，回环地址见首行 JSON 的 `endpoint`。仅在此测试进程内用固定响应代替 GitHub，首次轮询等待 1 秒即可。向标准输入写入 `stop` 并换行即可退出。不得把该脚本作为正式 Worker 入口。

## 服务配置

[wrangler.jsonc](wrangler.jsonc) 中是本机 D1 占位 ID。服务维护者需在自己的 Cloudflare 账号配置 D1，使用独立的 `wrangler.live.jsonc` 填入实际数据库 ID，应用 [migrations](migrations) 下的迁移后再发布 `src/index.mjs`。配置以下 Worker 变量，本地开发时可用不提交的 `.dev.vars`。

| 变量 | 含义 |
| --- | --- |
| `GITHUB_CLIENT_ID` | 启用 [Device Flow](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/authorizing-oauth-apps) 的 OAuth App 客户端 ID |
| `ADMIN_GITHUB_IDS` | 用英文逗号分开的管理员 GitHub 数字 ID。留空则没有管理员 |

授权采用空 scope。设备码仅以密文进入 D1，密钥由一次性随机登录凭据派生。GitHub 令牌只在换取公开用户身份时暂用，未向 GitHub 发起撤销，不保存邮箱、GitHub 令牌或个人密钥。用户可在 GitHub 应用授权页主动撤销授权。PicaKeep 会话仅在 D1 保存哈希，有效期 12 小时，注销删除当前会话。服务端只用当前配置中的数字 ID 判断管理权限。

## 数据与边界

- 每份快照最多 100 条，正文按 schemaVersion 存独立行，限制为 950,000 字节。单次请求最多 1,500,000 字节，批量最多 5 份自己的清单。使用 [D1 的批次事务](https://developers.cloudflare.com/d1/worker-api/d1-database/) 同时校验期望版本、写入正文与摘要、扣额度、写幂等响应。等价的同版本更新不扣额度。幂等键保留 24 小时。
- 北京时间每天每账号 50 份。半公共修改按提交者当日剩余额度在批准时扣除。拒绝、撤回或版本冲突均不改线上内容。作者与协作者身份来自会话，协作者不能改权限、分档或备注公开选项。
- 分级表 [src/rules.json](src/rules.json) 与 Flutter 共用。服务端用来源元数据重算，无法验证来源站点元数据本身的真伪。设置中的分档仅是展示偏好。更新词表时递增 version，管理员重复 POST `/api/v1/admin/recalculate` 直到 updated 为 0。旧版清单完成重算前不进入公开结果，基于旧规则的待审批提交作废。
- 全年龄只返回可见条目、可见数量和首个可见封面引用。隐私权限是协作编辑权限，已发布的 private 清单也可按档位公开阅读。置顶优先于推荐，然后按更新时间、累计点赞、近 30 天更新清单点赞数或按小时轮换的随机权重排序。列表用复合游标翻页。画师索引对清单内相同署名去重并记录可见档位，迁移时回填已有清单，正文增改或删除在同一事务内同步索引。公开读取在边缘缓存 30 秒，命中时仍从 D1 读取一行版本。清单发布、更新、管理员隐藏、恢复、点赞、作者资料变更均触发版本切换，客户端向 Worker 发起新请求时不再命中旧缓存。应用内本地缓存仍按客户端刷新策略处理。手动刷新用 `Cache-Control: no-cache`，私有响应禁止缓存。
- 举报和审批通知按用户读取，不使用设备推送。管理操作必须有理由并写审计。管理员首次登录前的举报仍可从待处理队列读取。收件箱展示最新 100 条，待处理审批最多 30 条，举报与隐藏清单各显示 100 条。规模增大后可补游标。
- 本机测试无法确认真实 OAuth 应用配置、真实来源标签、workers.dev 访问策略、远端 [D1 限额](https://developers.cloudflare.com/d1/platform/limits/) 或 [Workers CPU 开销](https://developers.cloudflare.com/workers/platform/limits/)。上线前需在维护者环境检查这些条件。
