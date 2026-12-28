# 声明式自定义源 v1

在「设置 → 漫画源 → 声明式自定义源」导入本地 `.json`、公开 HTTPS 配置 URL，或声明式目录。应用显示修订、能力和网络权限，确认后才安装。定义编辑会重新校验权限；「复制定义 JSON」只导出定义。运行账号与 Cookie 存在独立安装目录。

本协议是有限的宿主解释器。支持 JSON Pointer 和 HTML CSS 选择器，固定 HTTPS 请求，以及页面编号分页。不会运行 JS、签名表达式、图片解密、挑战脚本或远程代码。未知字段、协议版本、参数槽、游标模式均明确拒绝。

## 最小配置

以下地址是文档示例，不是可用网站。将其替换为自己有权使用的服务，并据实际响应修改映射。

```json
{
  "schemaVersion": 1,
  "sourceKey": "custom_sample",
  "name": "示例源",
  "revision": "1",
  "origins": {
    "api": ["https://example.invalid"],
    "image": ["https://images.example.invalid"]
  },
  "search": {
    "request": {"url": "https://example.invalid/search", "query": {"q": "{keyword}", "page": "{page}"}},
    "format": "json", "items": "/items",
    "fields": {"id": "/id", "title": "/title", "cover": "/cover", "tags": "/tags"},
    "pagination": {"mode": "page", "totalPages": "/pages"}
  },
  "detail": {
    "request": {"url": "https://example.invalid/book/{comicId}"},
    "format": "json",
    "fields": {"id": "/id", "title": "/title", "cover": "/cover", "chapters": "/chapters", "description": "/description"}
  },
  "images": {
    "request": {"url": "https://example.invalid/pages/{comicId}/{chapterId}"},
    "format": "json", "items": "/items", "fields": {"url": "/url"}
  }
}
```

搜索响应是 `{items:[{id,title,cover,tags}],pages:2}`。详情章节是有序的 `[{id:"chapter-a",title:"第一章"}]`；未提供章节时使用单章。图片响应是 `{items:[{url:"https://images.example.invalid/1.png"}]}`，须是可直接读取的完整原图。阅读索引从 1 开始，下载章节编号内部从 0 开始，宿主负责转换。

## 映射与能力

| 项目 | 合同 |
| --- | --- |
| JSON | 字段和 `items` 使用 JSON Pointer；空 Pointer 指当前节点。 |
| HTML | `items` 为 CSS 选择器；字段为 `{selector, attribute?, all?}`。没有 attribute 时取文本，all 返回列表。详情多章使用 chapterIds/chapterTitles 两个等长列表。 |
| 请求 | GET/POST；参数放在 query、固定域的 path 或 json/form body。`{keyword}`、`{page}`、`{option}`、`{entryId}`、`{comicId}`、`{chapterId}`由宿主提供并按位置编码。 |
| 搜索 | 可声明 options、defaultOption、supportsEmpty；未声明能力不显示入口。 |
| 浏览 | 可复用列表映射，声明 entries 的稳定 id、label、kind（recommend/ranking/category），options 从端点已声明列表选取。分类目录是该有限选项表。entryId 传原 id，不含源前缀。 |
| 分页 | `none` 或 `page`。page 必须映射服务端 totalPages 或布尔 next；过滤后条数不用于猜测总页数。 |
| 预览 | 可选 preview 列表，必须映射 1-based page 与独立 thumbnail。宿主每窗最多 12 项、压缩图 8 MiB、解码像素 16 Mi；不会用原图代替缩略图。 |
| 账号 | 有限 Cookie/Bearer：一次可选 GET CSRF 准备、一次 POST login、可选 logout。账号域单独声明，准备/退出须与登录 origin 一致。密码只存在本次登录 body；凭据不写定义或下载队列。 |
| 远端写入 | favorites.list/add/remove、comments.list/send 可选；要求账号契约。写请求仅一次 POST，显式 success 字段与预期值，不自动重试。 |

HTML CSS 是选择器，不是表达式语言。不存在 eval、动态 transform、自定义命令、任意文件访问或扩展能力兜底。

## 权限、更新和数据

所有请求与每跳重定向核对声明 origin，阻止内网地址，并把连接固定到已经校验的 DNS 地址。api/image/auth/update 权限分开；普通模板不得设置 Host、Cookie、Authorization、Proxy 或传输控制头。原图有宿主预算，定义不能提高预算。

定义限制 256 KiB；文本响应 4 MiB；列表 500 项；节点 50,000；深度 32；并发请求 3，连接与响应有超时。非法响应给出可重试失败。日志不记录登录请求体与响应中的秘密。

sourceKey 是稳定入口标识；installationId 是宿主随机生成的存储身份。删除定义会停止在线能力、暂停任务，保留下载、历史、收藏和旧账号文件。普通同名重装生成新身份，不自动继承旧账号。来源和所有 origin 集合匹配时，安装确认框才提供单独的旧身份恢复选项；用户必须主动勾选。

更新保持同一安装身份。内容改变必须更换 revision；旧任务固定旧修订，不兼容时暂停。新定义在校验、运行资料准备和索引落盘成功后才切换注册。坏配置隔离，不阻止其它源使用。已有下载在定义被移除后仍由本地读图链路读取。

## 测试与支持边界

`test/declarative_source_workflow_test.dart` 用隔离临时目录和真实 loopback HTTP 响应测试 JSON/HTML 解释、Unicode 参数、浏览分区、章节阅读、续传和安装事务。`declarative_source_account_test.dart`覆盖认证隔离、保存失败、过期响应和远端写入；`declarative_offline_identity_test.dart`覆盖移除源后的离线读图与旧身份隔离。

测试的 loopback 转发只由测试显式注入，生产导入配置没有该绕过入口。真实网站适配需要另外验证响应契约；通过配置校验不代表网站已经兼容。
