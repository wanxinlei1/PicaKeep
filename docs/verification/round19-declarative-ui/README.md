# 059 本地完整界面链路补充验收

执行者：Codex source_management；2026-10-12。主代理串行复测通过；下表对应实际完整链路断言，不包括真实站点/设备验收。

## 自动化矩阵

入口：`test/declarative_complete_ui_workflow_test.dart`，站点替身：`test/support/declarative_ui_fixture.dart`。两条测试分别使用JSON与HTML（JSON pointer/CSS selector），不使用fake ComicSource、fake provider、fake ReadingData、章节loader替身或下载写入替身。

| 流程 | 实际消费者与断言 | JSON | HTML |
| --- | --- | --- | --- |
| 安装与启动 | SourceDefinition.parse→DeclarativeSources.install→store提交索引→loadData→registry；仅runtime构造注入真实loopback transport | 通过 | 通过 |
| 搜索 | OnlineSearchPage输入含空格/符号/中文，提交→真实查询→真实映射卡；检查到达HTTP的原始关键词 | 通过 | 通过 |
| 详情 | 点击搜索卡进入DeclarativeComicPage；实际章节名称来自JSON/HTML响应 | 通过 | 通过 |
| 多章阅读 | 点击A进入ComicReadingPage，再点reader章节UI切B；ReaderWholeImage内RawImage真实8×12/10×12 PNG像素，不以占位或load函数返回成功代替 | 通过 | 通过 |
| 详情返回 | reader→详情→搜索；原search HTTP计数保持 | 通过 | 通过 |
| 本地收藏 | 实际收藏dialog创建文件夹与完成提交；SQLite持久target含installationId；ComicsPageView真实tile点击回原安装详情 | 通过 | 通过 |
| 停用封面 | 声明式收藏封面使用源受控provider；停用后重新挂载tile，HTTP计数不增长 | 通过 | 通过 |
| 浏览 | 真实registry/DeclarativeExploreProvider→ExploreResultPage→点击详情；section参数为声明entry ID | 通过 | 通过 |
| 下载UI | 实际ChapterDownloadSelection逐章点选/核验selected与check_circle/提交；真解释器加载两章，真transport写PNG/DB/队列；B收到503，A完成检查点保留 | 通过 | 通过 |
| 冷启动续传 | 销毁runtime并重新读取已提交安装索引；新manager仅从queue/checkpoint读盘，用户重试后完成B，A章节及原图HTTP次数为0 | 通过 | 通过 |
| 数据重载 | 重新初始化DownloadManager/LocalFavoritesManager；检查安装身份、章节完成集、B原字节和收藏target保持 | 通过 | 通过 |
| 移除源离线 | 移除定义/registry/runtime，再走真实DownloadedItem.createReadingPage；A/B均有解码PNG像素，HTTP请求为0 | 通过 | 通过 |

测试环境为临时目录、假来源`fixture.example`、127.0.0.1服务器；独立transport的测试origin只改目的socket地址，schema、域授权、数据解释、UI、事务、下载文件和图像解码均走生产代码。Widget test没有部署OS插件/DLL，磁盘配额只注入有界的可用空间观察值；文件盘点、配额准入/保留与图片解码不替换。运行命令由主代理串行：`flutter test --no-pub test/declarative_complete_ui_workflow_test.dart`。不使用真实账号/站点或设备。

结果证据：`docs/verification/round19-058-065/declarative-management-acceptance-test.log` 最终18秒、28项通过、`All tests passed`。其中本文件两项JSON/HTML均到`complete`，包括实际PNG解码、收藏/浏览、下载部分失败、冷启动续传和移除源后离线A/B像素；其余26项为源管理UI与声明式编辑/管理测试，不能都归到完整UI两项。真实收藏/下载可见性消费者打开的`app/local_trash.db`已在测试清理时明确关闭，夹具删除正常完成。

## 真机/真实站点手测清单

这些仅记录必须现场验证的因素，不能替代本地自动化，也不代表已执行。

| 项 | 前置条件与操作 | 通过证据 |
| --- | --- | --- |
| Android实际后台签到 | 用户明确开启Pica或JM自动签到，合法测试账号；检查各源JobScheduler注册；前后台、系统延期、省电及设备重启后观察；分别退出/停用单源 | 每源任务与登录态一致；不跨源取消；同账号同日不重复成功提交；实际延迟与服务端结果如实记录，不能要求准点 |
| 声明式真实HTTPS/服务器 | 用户批准的中性测试站点与定义；合法证书/CDN/DNS；安装、目录拉取、更新确认、JSON/HTML两种实际页面 | TLS/域白名单/重定向兼容；来源和授权域扩张需确认；拒绝页面/错误不得显示成功；封面与原图不带账号凭据 |
| 可选简单账号 | 批准测试账号/源已声明有限Cookie或Bearer登录、CSRF、收藏/评论；提交单条测试写操作后按约定清理 | 响应能确认成功；真实401/过期/配额被呈现；仅一次POST；未保存密码；重新启动会话可用或明确登录失败；清本源账号不影响其他源 |
| EH原图/profile/内容提示 | 合法测试账号、有权限画廊/无权限或额度不足画廊、真实profile列表 | nw真假和确认流程正确；原图实际URL/权限拒绝按语义回退；profile“不修改”真实有效；不把显示解码策略当源站原图 |
| JM远端版本/域名/分流 | 批准访问当前服务，逐项切手动/自动线路、获取域和合法客户端版本、切图片分流 | 远端协议仍兼容；85/17/89持久值对应下一请求；失败保旧设置；手动404不会私自重选 |
| 原生reader平台适配 | 明确设备ID、已核对debug/profile APK路径，保数据覆盖安装；触摸、系统返回、旋转、系统后台/恢复 | 同一页与章节恢复；实际图片呈现；无原生纹理/内存/系统UI异常；留像素截图和设备/模式证据 |

## 明确的实现缺口

iOS当前仓库没有后台宿主工程，自动签到未实现；UI只允许手动尝试。它属于未实现能力，不能归类成“只待iOS真机测试”。Android已有原生JobScheduler/宿主与本地编译、锁后fresh快照合同，但系统实际唤醒行为仍须真机验收。其他不支持的账号协议（JS、OAuth、任意脚本变换）不属于简单声明式能力，必须明示不支持，不能用登录占位模拟。
