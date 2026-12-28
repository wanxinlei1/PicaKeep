# 第十九轮 058—065 与用户后续需求验证

> 本页全量和APK是17:45的历史交付快照。用户再次报告JM失败后的最新源码、验证及产物以[JM内存修复](../jm-memory-20261012/README.md)为准；此前日志与校验保持归档。

2026-10-12 最新源码验收：**4361 passed / 55 skipped / 0 failed**，lib/test 分析无问题，debug APK 构建成功。该结果包含 JM 保存方式、收藏字段顺序、顶部搜索输入与条件清除，以及 AI 按需看封面、中文思考、生成中滚动、排队和动作边界引导。

| 验证 | 最终证据 |
| --- | --- |
| 全套 Flutter 测试 | [文本日志](flutter-test-acceptance.log)、[结构化事件](flutter-test-acceptance.jsonl)、[核对统计](flutter-test-acceptance-summary.json)；4361 通过、55 跳过、0 失败。 |
| 静态分析 | [flutter-analyze-acceptance.log](flutter-analyze-acceptance.log)；No issues found，45.4 秒。 |
| debug APK | [flutter-build-apk-debug-acceptance.log](flutter-build-apk-debug-acceptance.log)；assembleDebug 成功，105.5 秒。 |
| AI 最新专项 | [ai-cover-steering-ui-acceptance-test.log](ai-cover-steering-ui-acceptance-test.log)；68 通过、0 失败，21 秒；28 封面＋14 调度＋15 页面＋1 EH 文字链接＋10 实际 loopback 传输。 |
| 最新搜索与收藏消费 | [search-display-top-input-acceptance-test.log](search-display-top-input-acceptance-test.log)；42 项通过，最终全套也再次运行。 |
| 条件性跳过 | [分类说明](skipped-tests.md)、[逐项清单](flutter-test-acceptance-skips.json)；未计入通过，不等同于 55 项手机手测。 |

APK：`build/app/outputs/flutter-apk/app-debug.apk`，**228,408,973 bytes**，SHA-256 `9d319a62cbac8d0e43c4f6e4d4d95df7b8583efe6becf230f003510f35381aa5`。命令、统计和校验见 [artifact-verification.json](artifact-verification.json)。只构建 debug；没有安装、卸载、清设备数据或提交 Git 改动。

更多专项的范围和结果见 [执行报告](../../round19-058-065-execution.md)，现场操作及通过标准见 [手测清单](../../round19-manual-checklist.md)，声明式源协议见 [使用说明](../../declarative-sources/README.md)。真实账号、原站、模型服务、系统输入法与后台调度尚未验收；058 iOS 后台缺宿主。JM当前已新增有界重排，报告尺寸两种编码均通过自动化，原作品和设备表现仍未实测；更大超预算图片继续明确拒绝，见上述最新记录。

## 历史证据

此前 `flutter-test-delivery.log` 的 4112／55、`flutter-analyze-delivery.log` 和 `flutter-build-apk-debug-delivery.log` 是用户后续需求之前的交付快照；旧 APK 校验另存 [artifact-verification-prior-delivery.json](artifact-verification-prior-delivery.json)，不作为当前产物证据。

初次整体失败、旧图片异步隔离问题与各轮候选日志均保留。AI 的历史 `ai-complete-first-ui-fixture-failure.log`、`ai-cover-steering-ui-delete-fixture-failure.log`、`ai-cover-steering-ui-first-wire-failure.log` 分别记录早期失败；最终专项 68 与全套 4361 是修复后的独立通过结果，历史和专项计数不累加。

测试采用隔离临时数据、SQLite、真实文件与中性图片，网络替换为受控 adapter 或实际 loopback HTTP。没有访问用户模型 API、真实站点账号或设备。
