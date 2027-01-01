# 分享清单广场

核对范围为 2027-01-01 的客户端实现、独立 Worker、本机测试和临时 D1。生产环境、真实 OAuth、来源标签抽样及设备验收仍待完成。

## 入口和本地数据

- `lib/pages/share_plaza/plaza_preferences.dart` 管理显示、合并与服务根地址。默认关闭广场，空地址可离线写草稿。导航规则见 [AI 与主导航](ai-and-nav.md)。
- 收藏到本地的选择器提供分享档，本地收藏夹的更多操作也能进入。`plaza_entry.dart` 将选中作品转为来源快照，优先使用原始字段和同作品的有效详情缓存，不为补字段发起请求。纯本地条目允许留在草稿中，发布前须移除缺少有效线上身份的条目。
- `plaza_store.dart` 独立使用 `share_list.db`，不改收藏库。`plaza_editor.dart` 在内存中编辑，保存和提交分开。`plaza_publish.dart` 在确认后按固定顺序提交快照，重试复用提交键，更新带预期版本。单份至多 100 条，批量至多 5 份。仅显式公开的备注和自定义标签参与上传，不上传本地路径和封面文件。

## 浏览、分级和身份

- `plaza_feed.dart` 的发现栏随列表上滑隐藏，反向滑动浮出，回顶完整显示。松手吸附用 180 毫秒 easeOutCubic，减弱动画时直接切换。档位和搜索保留在顶部。各档分别保留分页、筛选和滚动位置，关闭的档位不构建列表。
- 客户端与后端共用 [来源规则](../../share_worker/src/rules.json)（含繁/日新字→简体 `fold` 映射），双端对齐 Unicode 空白/标点归一化、`[0-9]+users入り` 右边界及本地/包装协议拒绝正则。只有原始来源字段参与判定，缺必要证据时保守处理。`plazaFavorite` 仅校验来源存在且 `isEnabled`，不被 R18 源列表开关（`isListed`）阻断全年龄条目解析。服务端重算清单类型、可见条目、计数和封面引用。档位只控制展示，无法验证年龄或来源元数据真伪。
- 隐藏与整改闭环：作者自己的 `kind=mine` 列表与 `GET /api/v1/me/lists/:id`（仅作者与管理员，禁止缓存）可访问 `hidden` 清单；作者可 `PUT` 整改且保持隐藏，恢复由管理员通过 `restore` 完成。管理员可通过 `action: "feature"` 独立调整置顶/推荐而不发整改通知。通知与未读数按 `tier` 过滤（全年龄不泄漏 `list_type=3`，保留作者的 `hidden` 整改通知）。
- `plaza_api.dart` 按服务、路径和查询参数（含档位）区分公开缓存。五分钟内优先用本地命中，过期或手动刷新时协商 ETag。收到下架或删除信号后使旧副本失效。离线展示的内容可能滞后。账号请求单独发起。
- 客户端只在进程内保留广场会话，最长 12 小时。重启后重新登录。更换服务即清除会话。服务端通过 GitHub 设备流取得公开身份，以 GitHub 数字 ID 做身份和管理权限判断。发布后的“私密”仅限制编辑权，仍按档位公开可读。

## 服务和复验

[Worker 说明](../../share_worker/README.md) 与 [API 契约](../../share_worker/api.md) 记录 D1 迁移、部署参数、每日配额、审核、幂等和规则重算。Flutter 打包使用 `share_worker/src/rules.json`，请保留其相对路径。不要将测试用 `test/fixture.mjs` 发布为线上服务。

先在 `share_worker` 执行 `npm ci`，再运行 `npm test` 和 `npm run test:worker`。在仓库根目录运行 `flutter test test/plaza_worker_integration_test.dart` 可走通本机 HTTP 请求、临时 D1 及 Flutter 客户端。未安装 Miniflare 时该项会跳过。不要用跳过结果替代联调通过记录。
