# 073 验证记录

本轮实现默认点按／IME 排队、长按引导、按 pendingId 提升、队列避让标签，以及真实主导航恢复正确 displayItem 和首个可见刻度。执行期间用户更正了按钮空态：空闲始终显示「发送」，仅活动会话且无文字才显示停止生成的暂停图标；该更正已补测试。

## 自动化结果与版本范围

| 检查 | 实际结果 | 证据 |
| --- | --- | --- |
| 更正后的完整交互／锚点专项 | 40 通过，0 失败 | [JSON](idle-send-acceptance.jsonl)、[日志](idle-send-acceptance.log) |
| 更正后的 AI／LLM 回归 | 388 通过，0 失败 | [JSON](ai-regression-final.jsonl)、[日志](ai-regression-final.log) |
| 更正后的 lib/test 分析 | No issues found | [日志](analyze-idle-correction.log) |
| 全项目回归，按钮空态最后更正前 | 4394 通过，55 跳过，0 失败 | [JSON](flutter-test-final.jsonl)、[日志](flutter-test-final.log) |
| 既有阅读器清理夹具复查 | 22 通过，0 失败 | [日志](reader-existing-fixture-recheck.log) |

最终按钮更正仅改变空闲空文字时的文字／图标及对应 tooltip；已用最新 40 专项、388 AI 回归与分析覆盖，未将先前全量日志标为更正后的重跑。结果摘要见 [test-results-summary.json](test-results-summary.json)，55 个跳过项及原有原因见 [skipped-tests.json](skipped-tests.json)。未跳过新增 AI 故障来获得通过结果。

首次全量在既有 `reader_production_whole_routes_test.dart` 的 JM sharpFirst/layout=1 用例超时，随后出现 `!inTest` 断言；保留 [失败日志](flutter-test-acceptance.log)。共享工作区中的该夹具后来由其他工作更新，本侧线未修改它，复查和新全量均通过。定向测试中曾因未 pump 输入后的按钮状态、未 await IME action、假设 lazy 队列行已经创建、误把相对 scroll max 必须为正、以及把持久标签误认成 selectedPromptTags 产生夹具失败，候选日志保留，最终仍检查实际请求顺序、真实布局与实际标签删除。

## 锚点与刻度证据

测试通过生产 `NaviPane` 真正卸载再创建 AI 页，覆盖我／收藏／探索切出、底部恢复、长末条及历史中段。20、200、2000 条会话首次及三次重建都仅构建末尾 13 个不同 displayItem 下标；没有构建从 0 到末尾的历史前缀。首个可见帧第一刻度实际宽 10dp、最后刻度 14dp，避免只检查动画目标值而漏掉过渡。

旧候选的首次可见帧实测首刻度 12.292dp、末刻度 11.708dp，3 项失败，见 [tick-before.log](tick-before.log)。修正后各次实际宽度和构建下标在 [focused-ui-acceptance.log](focused-ui-acceptance.log) 与 [最新专项日志](idle-send-acceptance.log) 中记录。

## 构建、安装与复验

只构建 Android arm64 profile。D 盘曾耗尽，首个构建失败，未安装旧 APK。将一个具体生成文件转存至 E 盘并核对 SHA256 后，复制 1010 份非忽略源码／资产到独立 E 盘构建目录。未清理整个项目、卸载或清除设备数据。

构建源码逐文件哈希见 [build-source-manifest.json](build-source-manifest.json)，原快照见 [build-source-before-idle-correction.json](build-source-before-idle-correction.json)。更正只更新 staged `lib/pages/ai/ai_chat_page.dart`；没有覆盖共享工作区其他任务的代码。最新构建日志为 [build-profile-idle-correction.log](build-profile-idle-correction.log)。APK 位于 `E:/Codex_Temp/PicaKeep-073-20261012/source/build/app/outputs/flutter-apk/app-profile.apk`。

设备固定为 `192.168.5.14:5555`，包名 `lingxue.picakeep`，versionCode 14。安装采用明确 APK 路径的 `adb -s … install -r …`；没有卸载、清数据或新增模型请求。安装前会话和最后正文截图已保存，采样始终使用原有会话和设置。

第一轮有效采样在按钮空态更正前：三个其他主标签各预热一次，再各切回 4 次，共 12 次／447 帧；UI 最大 21.632ms、P95 5.044ms，raster 最大 10.520ms、P95 3.914ms。120Hz 的 8.333ms 预算下 UI 14 帧、raster 8 帧超时。原参考文件最大 UI 为 172.947ms，但操作窗口不同，不做精确百分比收益承诺，也不能把小于 50ms 当作全程 120Hz 达标。

采样通过 [collect_device_profile.py](collect_device_profile.py) 收取真实 `Flutter.Frame` 事件，按 VM 单调时钟标记 ADB 切回操作窗口，不用 Android gfxinfo 冒充 Dart UI 时长。CPU 第一窗口有 105 样本、1000µs 周期；旧参考为 410µs，inclusive 栈计数重叠，不能求和。第一次 CPU 因采样器未开启失败，第二次全窗响应超时；改用有界窗口和更大的响应限制后成功，候选错误保留。

首轮原始帧／操作窗口／timeline 和摘要保存在 `device-profile-final/`。113MB CPU 原始 JSON 已完整移至 [E 盘证据](E:/Codex_Temp/PicaKeep-073-20261012/evidence/device-cpu-before-idle-send-correction.json)，SHA256 为 `84699507DFFDD7EC58AB77470B34C9F44317903B66392D0E130C3D6196975858`，避免继续占满 D 盘；本地 [CPU 摘要](device-profile-final/device-cpu-summary.json) 保留。

## 复跑范围

```powershell
& 'E:/SDK/flutter_windows_3.38.5-stable/flutter/bin/flutter.bat' test --no-pub test/ai_chat_initial_anchor_workflow_test.dart test/ai_chat_generation_workflow_test.dart test/ai_conversation_steering_workflow_test.dart test/ai_chat_scroll_position_test.dart
& 'E:/SDK/flutter_windows_3.38.5-stable/flutter/bin/dart.bat' analyze lib test
```

只需真实系统／服务验证的项目见 [手测清单](../../round19-ai-073-manual-checklist.md)。本地夹具验证布局、队列顺序和已提交中性 POST 只一次；没有替代真实服务的工具结果／取消时延、原生输入法、TalkBack 或主观观感验收。

## 最终包的设备复验（空闲按钮更正后）

最后一次安装日志为 [device-install-idle-correction.log](device-install-idle-correction.log)，设备 `base.apk` 的 SHA256 与最终包一致，采样 CPU pid 与当前应用 pid 一致，见 [apk-device-manifest.json](apk-device-manifest.json)。最终包 88,461,025 字节，SHA256 `4cdf1541dc1151c20b2e3598ddb85702f8ea024bfded6f7579f7edbb83923290`。

同设备、原会话、120Hz，三个其他主标签各预热一次，再各切回 4 次：12 次、440 帧，UI 最大 **23.057ms**／P95 **4.957ms**，raster 最大 **11.459ms**／P95 **4.806ms**；UI **13** 帧、raster **9** 帧超过 8.333ms。每次恢复的 UI 最大均小于 50ms，没有复现参考的 172.947ms／93.930ms 长帧。窗口不同、CPU 周期不同，不承诺严格同窗的改善百分比；剩余 120Hz 超时是已测限制。

摘要、操作窗口、真实帧事件、最终空闲「发送」截图及 CPU 摘要在 [latest-device-profile/](latest-device-profile/device-profile-summary.json)。完整 timeline 和 102 样本的原始 CPU JSON 位于 `E:/Codex_Temp/PicaKeep-073-20261012/evidence/latest-device-profile/`，逐文件哈希在上述 APK manifest 中。调试采样器原值为 false，临时采样完成后已恢复 false，timeline streams 也恢复原值，见 [诊断清理记录](latest-device-profile/device-diagnostics-cleanup.json)。前面失败候选未完成清理的状态已随本次覆盖安装启动新进程重置；最后一次正确收尾。

### 自检

- 页面点按／IME 排队、长按一次引导、指定 ID 提升、普通 FIFO 和引导接受顺序：通过生产页面／controller 回归。
- 空闲空文字显示禁用「发送」；活动会话空文字显示可用暂停；只图片／标签／空白不算文字；停止完成后恢复发送：最新专项通过，最终设备截图确认空闲态。
- 12 种布局主题字号组合下队列独立滚动／展开、实际标签删除、Rect 避让、两 FAB 位置和安全接续：通过；实际原生输入法、真实服务与 TalkBack 列入手测。
- 20／200／2000 条实际 NaviPane 重建、长末条、首个可见刻度、历史阅读位置：通过；原有 index、clear、迟到 owner、封面与附件回归保留。
- 最终 AI 回归／分析、profile 构建、保留数据安装、同包设备采样和源码哈希：通过；全量的最后空态更正前时点已明确。

本次只回写本侧线产出的 073，没有把其他计划、主线 JM 修改或真实服务手测标成已完成。
