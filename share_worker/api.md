# 广场接口 v1

问题是把 128 号计划的清单发布、分级、协作和通知接入独立服务，确保客户端只能看到当前档位的数据。
方案用 Worker 校验会话和内容，D1 原子批次处理版本、额度、幂等与审批。
验收用本地 SQLite 和 Worker 请求测试覆盖分级、并发、权限和异常，再单列需要真账号的验证。

路径统一以 `/api/v1` 开头，JSON、时间戳均用 UTC 毫秒，用户及业务 ID 为字符串。除公开 GET 和登录以外均须 `Authorization: Bearer <sessionToken>`。失败返回 `{error:{code,message}}`，429 另带 `error.resetAt`，412（或 `error.code == "version"`）表示版本冲突需刷新，409 返回具体业务冲突原因（如状态变更或幂等键复用）。普通成功响应为 `{ok:true}` 或以下对象。禁止发送封面、路径、文件、凭据或隐藏的备注。

## 身份

- POST /auth/github/device/start，无参。返回 {flowToken,userCode,verificationUri,expiresIn,interval}，后两项为秒数。
- POST /auth/github/device/poll {flowToken}。等待时 202 {status:"authorization_pending"|"slow_down",interval}，成功 200 {sessionToken,expiresAt,user,remaining}。过期 410，拒绝 403。
- GET /me 返回 {user,remaining,resetAt,unread,pendingReports}。pendingReports 是指定 tier 下管理员的待处理举报数，非管理员为 0。user 是 {id,login,displayName,avatarUrl,isAdmin}，id 为 GitHub 数字 ID 的字符串。会话有效期 12 小时，POST /auth/logout 注销。

## 清单

- 公开 GET /lists?tier=all_age|r18&section=hot|comiket|artist|category|public&sort=latest|month|random|hot&q=&tag=&comiket=&authorId=&artist=&limit=20&cursor= 返回 {lists:[摘要],nextCursor:String?}。缺省全年龄、最新。GET /lists/{id}?tier=... 直接返回摘要和 items；不可见时 404。GET /authors/{id} 返回 {user}，公开用户不含 isAdmin。各查询参数可选。artist 用作品原始画师署名精确匹配，去首尾空白并忽略 ASCII 字母大小写；authorId 筛选清单发布者。
- 摘要 {id,title,description,author,publisherMode,permission,publishUserTags,themeTags,descriptionTags,comiket,listType,allAgeCount,totalCount,coverRef,version,status,createdAt,updatedAt,likes,pinned,recommended}。author 为公开用户。coverRef 为 {sourceKey,sourceComicId}。全年龄档仅有可见数量与可见封面。comiket 为 1 至 300 整数或 null。
- POST /lists 需 Idempotency-Key 请求头。PUT /lists/{id} 需 If-Match 或 expectedVersion。均提交完整清单 {title,description,publisherMode:"all_age"|"r18",permission:"private"|"semiPublic"|"public",publishUserTags:bool,themeTags:String[],descriptionTags:String[],comiket,items:[条目]}。发布成功返回 {id,version,listType,totalCount,allAgeCount,remaining}，待审批时 202 {proposalId,status:"pending"}。其他人编辑不能更改发布档位、权限或备注公开设置。混合清单更新需以完整副本为基础，不能用全年龄摘要覆盖。
- 条目 {sourceKey,sourceComicId,title,author,sourceName,sourceTags:String[],sourceCategories:String[],xRestrict:int?,isMasked:bool?,userTags:String[],userNote}。顺序按数组。服务端自行计算并返回 allAgeEligible 和 ratingRuleVersion。关闭 publishUserTags 时不上传 userNote 和 userTags。
- POST /lists/batch 需 Idempotency-Key，提交 {lists:[完整清单]}，更新项带 id 和 expectedVersion。单批 1–5 份本人的清单。返回 {lists:[发布结果],remaining}。DELETE /lists/{id} 删除自己的清单。
- GET /me/lists?tier=...&kind=mine|saved|recent，分页格式同公开列表（`kind=mine` 含作者自己的 `hidden` 清单，`saved`/`recent` 仅返回 `published`）。GET /me/lists/{id}?tier=... 为私有详情（作者与管理员可读 `hidden`，全年龄档不返回 `list_type=3`，禁止缓存）。GET /me/lists/{id}/state?tier=... 返回 {liked,saved}。PUT /lists/{id}/like、/save、/recent 均发 {value:true|false}，按档位校验可见性，缺失或隐藏返回 404，最近读取最多 5 份。
- POST /lists/{id}/report {reason} 按档位举报他人公开清单（缺失或隐藏返回 404）。GET /me/notifications?tier=... 返回按档位过滤的 {notifications:[{id,kind,message,listId,proposalId,createdAt,read}],unread}（全年龄排除 `list_type=3`，保留作者的 `hidden` 整改通知）；POST /me/notifications/read?tier=... {id}，省略 id 全部已读。
- GET /me/proposals?tier=... 返回 {proposals:[{id,listId,authorId,submitterId,status,expectedVersion,createdAt,list}]}，只看自己提交或待自己审批的待处理项。清单版本更新后，基于旧版本的待审批项自动标记为 `obsolete`。POST /proposals/{id}/{approve|reject|withdraw}。仅通过时扣提交者额度并更改清单，拒绝、撤回不扣并清理提交者对应幂等记录。作者可 `PUT /lists/{id}` 整改自己的 `hidden` 清单（保持 `hidden` 状态）。
- GET /admin/reports?tier=... 返回 {reports:[{id,listId,title,reason,createdAt}],hidden:[摘要]}。POST /admin/lists/{id} {action:"notice"|"hide"|"restore"|"dismiss"|"feature",reason,pinned?,recommended?,reportId?}，忽略时必传 reportId，`feature` 仅更新置顶/推荐并记审计、不发整改通知。POST /admin/recalculate 以每批最多 10 份更新旧规则清单且保留原 `updated_at`，返回 {updated}，重复至 0。

公开请求不传 Authorization，带 ETag 可请求 304。私有数据不缓存。
