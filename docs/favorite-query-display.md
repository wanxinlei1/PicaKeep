# 收藏标签与搜索词的显示字段

默认显示 `类型 - 内容 - 来源`。从 JM 作者标签 `むらさき*` 收藏后显示 `作者 - むらさき* - jm`。设置入口为 **设置 → 浏览 → 在线浏览 → 收藏标签和搜索词的字段顺序**，可以选择：

- 类型 - 内容 - 来源（默认）
- 内容 - 类型 - 来源
- 来源 - 类型 - 内容

设置只调整每一项的字段排列；收藏列表顺序、所属来源、原始可执行搜索词不变。主列表与“管理全部收藏”使用同一 formatter，显示来源的稳定 key（例如 `jm`、`ehentai`），来源不可用时保留条目并另作提示。

## 旧数据与真实标签

旧 `favoriteTags` 的 `source:query` Set 继续保留；首冒号之后的原查询、大小写、引号、星号、空格与旧来源别名不重写。旧裸查询没有可证明的标签类型，显示为 `搜索词`，不会凭词形猜成作者。例如旧 `JMComic:むらさき*` 默认显示 `搜索词 - むらさき* - jm`。

再次在真实 JM 作者标签长按菜单选择“收藏此标签查询”时，`OnlineComicTagsSection` 保有的 `rawNamespace=作者` 提供类型依据。仓库为同一条收藏补上作者元数据，仍是一个原查询项，显示成为 `作者 - むらさき* - jm`。标签内容来自 rawTag，显示译名不进入查询或元数据内容；EH 按首 namespace 拆内容，保有意义引号与后续冒号，原执行查询保持现有合同。

按照后续用户对搜索布局的明确纠正，搜索准备页没有独立“收藏当前搜索词”按钮，也没有额外“历史操作”按钮。历史条目自身的长按/右键/键盘菜单可“收藏到指定源”，弹窗明确选择来源；普通点击保回填/搜索行为。收藏区自身保留删除、清空与“管理全部收藏”。原063计划T4中当前输入区独立入口的描述应按此用户纠正理解。

## 存储与接口

`favoriteQueryMetadata` 是可选伴随 SharedPreferences StringList；每个字符串为 JSON 记录，字段 `sourceKey`、`rawQuery`、`kind`（query/author/tag）、`content`、`namespace`。身份键使用 JSON 编码的 `(canonicalSourceKey, 原始rawQuery)`，不依赖内容里有没有冒号或引号。没有元数据就按原 query 显示。

```dart
await QueryCollections.addFavorite('jm', 'むらさき*',
    metadata: const FavoriteQueryMetadata(
        kind: FavoriteQueryKind.author,
        content: 'むらさき*',
        namespace: '作者'));

final text = FavoriteQueryDisplayOrder.fromSettings(appdata.settings)
    .format(QueryCollections.favorites.first);
```

- `addFavorite` 仍返回是否新增收藏；同一旧项补元数据返回 false，但提交后发布 changes，让显示更新，不新增或移动该项。
- `metadataFor(sourceKey, rawQuery)` 读取可选类型事实；没有真实依据的旧数据返回 null。普通任意搜索词不需要元数据。
- `removeFavorite`/清空同时移除对应 companion；串行保存所有相关 prefs 键后才发表 memory 与 changes。任一写失败回滚原 prefs 缓存/持久键，保旧可见状态。
- `Appdata.readDeferredData` 重读 companion；`persistAppdata`/`persistCurrent` 与备份均保有元数据，孤立元数据按现有收藏身份过滤。
- `query_collections.json` 备份版本2包含可选 companion；导入仍接受版本1。合并保既有条目和元数据，包内类型元数据按明确身份合并，不从旧字符串推测。
- `settings[173]` 保存三个 field-order 值。缺失或非法值回默认；同版本 `.picadata` 明确恢复173，旧包缺失173保当前选择。高位设置只有明确白名单被恢复，未来未知槽仍保当前值。

## 本地验收证据

E-FQD-01：`test/favorite_query_metadata_test.dart` 的6项在根统一runner通过，覆盖三种排列和legacy fallback、别名和原词、持久化/重读/v2及v1、companion实际写失败的添加/删除/导入回滚、真实JM作者菜单补旧项类型、EH引号/首namespace、实际173设置保存/重载/失败回滚与列表顺序不变。

```powershell
flutter test --no-pub test/favorite_query_metadata_test.dart test/query_collections_workflow_test.dart test/user_data_transfer_test.dart --reporter expanded
```

首轮三文件为30通过、1失败；唯一失败是既有备份测试固定期望设置长度173，新槽使实际174。已将该断言和 Pixiv defaults 测试改按 `Appdata().settings.length`，不改变数据/权限/业务断言。

修正后根统一重跑上述三文件，最新 `docs/verification/round19-058-065/favorite-metadata-acceptance-test.log` 结尾 `00:01 +31: All tests passed!`：**31通过、0失败、0跳过**。日志SHA256 `a239ee228fdef4d998718d47c6f9ea0fa1eded5d56a53857c98375f72708e68e`。这是6项新功能用例和既有查询/真实zip备份回归的联合结果；生产列表额外显示矩阵与最终全仓结果由根另记录，不在此提前声明。

F-FQD-01：旧裸查询不能证明作者类型，故保搜索词fallback；真实JM标签提供作者类型后对同身份补metadata。P-FQD-01调用路径为生产JM标签原namespace → TagAction菜单 → QueryCollections串行收藏/伴随存储 → Appdata重读 → 统一formatter → 搜索主列表/管理列表。设置路径为浏览设置173 → 原设置持久化/回滚 → displaySettingsVersion → 仅显示重建，原查询身份不变。

实现新增文件为 `lib/foundation/favorite_query_display.dart`、`lib/pages/settings/favorite_query_display_setting.dart`；类型和伴随事务位于 `lib/foundation/query_collections.dart`，标签入口在 `lib/components/tag_actions.dart`，源存储和备份集成在 `lib/base.dart` 与 `lib/foundation/user_data_transfer.dart`。离线fixture、临时数据与模拟preferences不使用用户账号/收藏；原站或设备的验证未包含在此功能用例中。
