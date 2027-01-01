// 分享清单广场 ·「我的清单 → 选作品 → 两档去向选择器 → 编辑器」流程冒烟测试。
//
// 覆盖 task-4 的验收面：
// * 广场「我的清单」→ 我的清单页（草稿 / 已发布切档、卡片信息、空态）；
// * 草稿 / 已发布卡片 → 编辑器（只断言进入「编辑清单 / 新建清单」或 byType，
//   不依赖占位页专属文案，编辑器真实接入后仍成立）；
// * 新建清单 → 选择作品多选 / 取消 / 清空 / 未选禁用 / 样目为全年龄；
// * 收藏+ → 两档去向选择器：标题行两档、左档分组筛选与 N 计数、右档 0 选择禁用、
//   两档切换保留各自选择；
// * 左档确认 →「已添加 N 本到 M 个收藏夹」反馈 + 退出多选；重开回到默认态；
// * 取消（遮罩 / 返回 / 下滑）→ 不产生反馈、不落待建收藏夹、选择保留；
// * 右档确认 → 编辑器；返回后新草稿 / 合并后的草稿进入「我的清单」；
// * 390 / 360 / 320 不溢出；键盘弹起时底部浮层不溢出；深色模式不破版。
//
// 不启动 runner、不构建 APK、不读写真实数据。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pages/my_lists_page.dart';
import 'preview.dart';
import 'tokens.dart';

const ValueKey<String> _draftsTab = ValueKey<String>('my-lists-tab-drafts');
const ValueKey<String> _publishedTab = ValueKey<String>(
  'my-lists-tab-published',
);
const ValueKey<String> _sheetLocalTab = ValueKey<String>(
  'share-dest-tab-local',
);
const ValueKey<String> _sheetPlazaTab = ValueKey<String>(
  'share-dest-tab-plaza',
);
const ValueKey<String> _pickAdd = ValueKey<String>('pick-add-button');
const ValueKey<String> _pickClear = ValueKey<String>('pick-clear-button');
const ValueKey<String> _newFolderField = ValueKey<String>(
  'share-dest-new-folder-field',
);
const ValueKey<String> _createFolder = ValueKey<String>(
  'share-dest-create-folder',
);
const ValueKey<String> _confirmLocal = ValueKey<String>(
  'share-dest-confirm-local',
);
const ValueKey<String> _confirmPlaza = ValueKey<String>(
  'share-dest-confirm-plaza',
);
const ValueKey<String> _handle = ValueKey<String>('share-dest-handle');
const ValueKey<String> _emptyCreate = ValueKey<String>(
  'my-lists-empty-create',
);
const ValueKey<String> _listCreate = ValueKey<String>('my-lists-create');

Finder _key(Key key) => find.byKey(key);

/// 顶栏「我的清单」已移除：从侧栏快捷入口进「我的清单」。
Future<void> _openMyListsFromDrawer(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey<String>('plaza-title')));
  await tester.pumpAndSettle();
  await tester.tap(
    find.byKey(const ValueKey<String>('plaza-drawer-my-lists')),
  );
  await tester.pumpAndSettle();
}

Future<void> _setViewport(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 从预览入口（广场）进入「我的清单」。
Future<void> _openMyLists(WidgetTester tester) async {
  await tester.pumpWidget(const SharePlazaPreviewApp());
  await tester.pumpAndSettle();
  expect(find.text('广场'), findsOneWidget);
  await _openMyListsFromDrawer(tester);
  expect(find.text('我的清单'), findsOneWidget, reason: '应进入我的清单页');
  expect(find.text('收进来的，慢慢理成清单。'), findsOneWidget);
}

/// 在「我的清单」点底部主按钮「新建清单」，进入选择作品页。
Future<void> _openPickItems(WidgetTester tester) async {
  await tester.tap(find.byKey(_listCreate));
  await tester.pumpAndSettle();
  expect(find.text('选择作品'), findsOneWidget, reason: '应进入选择作品页');
  expect(find.text('已选 0 项'), findsOneWidget);
}

/// 点选 / 取消选择一件作品（先把卡片滚进视口）。
Future<void> _tapPickItem(WidgetTester tester, String title) async {
  final Finder item = _key(ValueKey<String>('pick-item-$title'));
  await tester.ensureVisible(item);
  await tester.pumpAndSettle();
  await tester.tap(item);
  await tester.pumpAndSettle();
}

/// 按「收藏+」打开两档去向选择器（要求「收藏+」当前可用）。
Future<void> _openSheet(WidgetTester tester) async {
  expect(
    _isFilledEnabled(tester, _pickAdd),
    isTrue,
    reason: '有选择时「收藏+」应可用',
  );
  await tester.tap(_key(_pickAdd));
  await tester.pumpAndSettle();
  expect(
    _key(_sheetLocalTab),
    findsOneWidget,
    reason: '应按「收藏+」打开两档去向选择器',
  );
}

/// 点左档的一个收藏夹行（先滚到它）。
Future<void> _tapSheetFolder(WidgetTester tester, String name) async {
  final Finder row = _key(ValueKey<String>('share-dest-folder-$name'));
  await tester.ensureVisible(row);
  await tester.pumpAndSettle();
  await tester.tap(row);
  await tester.pumpAndSettle();
}

/// 以遮罩点击取消关闭浮层。
Future<void> _dismissSheetByBarrier(WidgetTester tester) async {
  await tester.tapAt(const Offset(10, 10));
  await tester.pumpAndSettle();
  expect(_key(_sheetLocalTab), findsNothing, reason: '点遮罩应关闭浮层');
}

/// 判断一行 / 一张卡当前是否处于选中态（选中标记是 check_rounded 图标）。
bool _isSelectedRow(WidgetTester tester, String key) {
  final Finder row = _key(ValueKey<String>(key));
  return find
      .descendant(of: row, matching: find.byIcon(Icons.check_rounded))
      .evaluate()
      .isNotEmpty;
}

/// FilledButton（含 FilledButton.icon）当前是否可用。
bool _isFilledEnabled(WidgetTester tester, Key key) {
  final Widget widget = tester.widget(_key(key));
  expect(widget, isA<FilledButton>(), reason: '$key 应是 FilledButton');
  return (widget as FilledButton).enabled;
}

/// TextButton（含 TextButton.icon）当前是否可用。
bool _isTextEnabled(WidgetTester tester, Key key) {
  final Widget widget = tester.widget(_key(key));
  expect(widget, isA<TextButton>(), reason: '$key 应是 TextButton');
  return (widget as TextButton).enabled;
}

/// 断言当前最上层是编辑器：标题是「编辑清单 / 新建清单」之一，且来源页被盖住。
///
/// 不依赖占位页的专属文案（「编辑器正在赶来」等）；真实编辑器接入后仍成立。
void _expectOnEditor(WidgetTester tester, {required String reason}) {
  final bool hasEditorTitle = find.text('编辑清单').evaluate().isNotEmpty ||
      find.text('新建清单').evaluate().isNotEmpty;
  expect(
    hasEditorTitle,
    isTrue,
    reason: '$reason（应以「编辑清单 / 新建清单」标题出现）',
  );
  expect(find.text('选择作品'), findsNothing, reason: '$reason：选择页应被盖住');
  expect(find.text('我的清单'), findsNothing, reason: '$reason：我的清单应被盖住');
}

/// 通过 Navigator 强制弹出栈顶（编辑器）。不依赖编辑器自己的返回按钮 / Tooltip，
/// 也不依赖它的未保存改动确认。
Future<void> _popTopRoute(WidgetTester tester) async {
  final BuildContext context = tester.element(find.byType(Scaffold).first);
  Navigator.of(context).pop();
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('广场 → 我的清单：草稿/已发布两档切换、卡片信息，两种卡片都能进编辑器', (
    WidgetTester tester,
  ) async {
    await _setViewport(tester, const Size(390, 844));
    await _openMyLists(tester);

    // ── 卷首 + 草稿栏 ───────────────────────────────────────────────
    expect(find.text('我的清单'), findsOneWidget);
    expect(find.text('私人书单'), findsOneWidget);
    expect(find.text('收进来的，慢慢理成清单。'), findsOneWidget);
    expect(find.textContaining('草稿仅存本机'), findsOneWidget);
    expect(find.text('共 3 份'), findsOneWidget);
    expect(find.text('草稿'), findsOneWidget);
    expect(find.text('已发布'), findsOneWidget);

    // 三份草稿卡：标题、条目数 / 全年龄可见数、上次保存（本地草稿）、类型小标
    expect(find.text('雨天与旧书摊之间'), findsOneWidget);
    expect(find.text('下班后的三分钟散步'), findsOneWidget);
    expect(find.text('只适合在深夜看的几本'), findsOneWidget);
    expect(find.text('部分可见'), findsOneWidget);
    expect(find.text('5 条 · 全年龄可见 5 条'), findsNWidgets(2));
    expect(find.text('6 条 · 全年龄可见 3 条'), findsOneWidget);
    expect(find.textContaining('今天 21:14 保存 · 仅本机'), findsOneWidget);
    expect(find.textContaining('仅本机'), findsNWidgets(3));
    expect(_key(_listCreate), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 草稿卡 → 编辑器
    await tester.tap(
      _key(const ValueKey<String>('my-list-card-local-draft-rainy-bookstall')),
    );
    await tester.pumpAndSettle();
    _expectOnEditor(tester, reason: '点草稿应进入编辑器');
    await _popTopRoute(tester);
    expect(find.text('我的清单'), findsOneWidget);
    expect(find.text('共 3 份'), findsOneWidget);

    // ── 切到已发布 ────────────────────────────────────────────────
    await tester.tap(_key(_publishedTab));
    await tester.pumpAndSettle();
    expect(find.text('共 2 份'), findsOneWidget);
    expect(find.text('雨天适合重读的六本旧书'), findsOneWidget);
    expect(find.text('住在城市缝隙里的小东西'), findsOneWidget);
    expect(find.text('雨天与旧书摊之间'), findsNothing);
    expect(find.textContaining('2 天前更新'), findsOneWidget);
    expect(find.textContaining('仅本机'), findsNothing);
    expect(tester.takeException(), isNull);

    // 已发布卡 → 编辑器
    await tester.tap(
      _key(
        const ValueKey<String>('my-list-card-mine-published-rainy-rereads'),
      ),
    );
    await tester.pumpAndSettle();
    _expectOnEditor(tester, reason: '点已发布清单应进入编辑器');
    await _popTopRoute(tester);
    expect(find.text('共 2 份'), findsOneWidget);

    // 切回草稿 → 回到草稿栏
    await tester.tap(_key(_draftsTab));
    await tester.pumpAndSettle();
    expect(find.text('雨天与旧书摊之间'), findsOneWidget);
    expect(find.text('共 3 份'), findsOneWidget);

    // 返回广场
    await tester.tap(find.byTooltip('返回广场'));
    await tester.pumpAndSettle();
    expect(find.text('广场'), findsOneWidget);
    // 顶栏「我的清单」已移除（入口只在侧栏）；广场顶栏右侧现在是齿轮「广场设置」。
    expect(
      find.byKey(const ValueKey<String>('plaza-settings-button')),
      findsOneWidget,
    );
  });

  testWidgets('选择作品：全年龄样目、多选/取消/清空、已选 N 项、未选时「收藏+」禁用', (
    WidgetTester tester,
  ) async {
    await _setViewport(tester, const Size(390, 844));
    await _openMyLists(tester);
    await _openPickItems(tester);

    // 未选禁用：收藏+ 与 清空
    expect(find.text('已选 0 项'), findsOneWidget);
    expect(_isFilledEnabled(tester, _pickAdd), isFalse);
    expect(_isTextEnabled(tester, _pickClear), isFalse);
    expect(find.text('先挑几本喜欢的作品'), findsOneWidget);

    // 至少 6 个样目（封面 + 标题 + 作者），全部取自全年龄样目
    for (final String title in <String>[
      '猫与旧书店',
      '雨夜慢车',
      '纸上花园',
      '云上邮差',
      '夏日汽水',
      '北境旅人',
    ]) {
      expect(
        _key(ValueKey<String>('pick-item-$title')),
        findsOneWidget,
        reason: '应显示样目《$title》',
      );
    }
    expect(find.text('月亮背面'), findsNothing);
    expect(find.text('晚班车第七节车厢'), findsNothing);
    expect(tester.takeException(), isNull);

    // 点选 1 项 → 已选 1 项；按钮可用；清空可用
    await _tapPickItem(tester, '猫与旧书店');
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(_isSelectedRow(tester, 'pick-item-猫与旧书店'), isTrue);
    expect(_isFilledEnabled(tester, _pickAdd), isTrue);
    expect(_isTextEnabled(tester, _pickClear), isTrue);
    expect(find.text('点「收藏+」选择去向'), findsOneWidget);

    // 再选 1 项 → 已选 2 项
    await _tapPickItem(tester, '雨夜慢车');
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(_isSelectedRow(tester, 'pick-item-雨夜慢车'), isTrue);

    // 再点一次取消 → 已选 1 项；再点选回 → 2
    await _tapPickItem(tester, '雨夜慢车');
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(_isSelectedRow(tester, 'pick-item-雨夜慢车'), isFalse);
    await _tapPickItem(tester, '雨夜慢车');
    expect(find.text('已选 2 项'), findsOneWidget);

    // 顶部「清空」→ 0 项，收藏+ 再次禁用
    await tester.tap(_key(_pickClear));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项'), findsOneWidget);
    expect(_isSelectedRow(tester, 'pick-item-猫与旧书店'), isFalse);
    expect(_isFilledEnabled(tester, _pickAdd), isFalse);
    expect(_isTextEnabled(tester, _pickClear), isFalse);
    expect(tester.takeException(), isNull);

    // 返回我的清单
    await tester.tap(find.byTooltip('返回我的清单'));
    await tester.pumpAndSettle();
    expect(find.text('我的清单'), findsOneWidget);
    expect(find.text('共 3 份'), findsOneWidget);
  });

  testWidgets('两档去向：标题行两档开关、分组筛选、左档 N 计数、切换保留各自选择、右档 0 选择禁用与草稿单选', (
    WidgetTester tester,
  ) async {
    await _setViewport(tester, const Size(390, 844));
    await _openMyLists(tester);
    await _openPickItems(tester);
    await _tapPickItem(tester, '猫与旧书店');
    await _tapPickItem(tester, '雨夜慢车');
    expect(find.text('已选 2 项'), findsOneWidget);
    await _openSheet(tester);

    // 标题行就是两档：收藏到本地 | 分享到广场
    expect(_key(_sheetLocalTab), findsOneWidget);
    expect(_key(_sheetPlazaTab), findsOneWidget);
    expect(find.text('收藏到本地'), findsOneWidget);
    expect(find.text('分享到广场'), findsOneWidget);
    expect(find.text('已选 2 本'), findsOneWidget);
    expect(find.text('点收藏夹选择，取消不会改动任何收藏。'), findsOneWidget);
    expect(find.text('添加到 1 个收藏夹'), findsOneWidget);
    expect(_isSelectedRow(tester, 'share-dest-folder-想看短篇'), isTrue);
    expect(_isSelectedRow(tester, 'share-dest-folder-睡前读物'), isFalse);
    expect(tester.takeException(), isNull);

    // 左档：加选收藏夹 →「添加到 N 个收藏夹」的 N 随选中夹数变化
    await _tapSheetFolder(tester, '睡前读物');
    expect(find.text('添加到 2 个收藏夹'), findsOneWidget);
    await _tapSheetFolder(tester, '雨天书单');
    expect(find.text('添加到 3 个收藏夹'), findsOneWidget);

    // 轻量分组筛选只影响可见列表，不清空已选（顶部仍是两档，没有第三档）
    final Finder authorGroup = _key(
      const ValueKey<String>('share-dest-group-author'),
    );
    await tester.ensureVisible(authorGroup);
    await tester.pumpAndSettle();
    await tester.tap(authorGroup);
    await tester.pumpAndSettle();
    expect(
      _key(const ValueKey<String>('share-dest-folder-南屿的雨夜')),
      findsOneWidget,
    );
    expect(
      _key(const ValueKey<String>('share-dest-folder-想看短篇')),
      findsNothing,
    );
    expect(find.text('添加到 3 个收藏夹'), findsOneWidget);
    expect(find.text('已选 2 本'), findsOneWidget);

    // 切右档：草稿列表 + 底部「新建清单」+ 底栏「保存」；已选条目数保留
    await tester.tap(_key(_sheetPlazaTab));
    await tester.pumpAndSettle();
    expect(find.text('· 仅保存到本地草稿清单'), findsOneWidget);
    expect(find.text('先存入本地草稿，发布前不会上传'), findsNothing);
    expect(
      find.text('先选好草稿，或新建一份；点「保存」后才会存入本地草稿。'),
      findsNothing,
    );
    // 这里只有 3 份草稿，不出现搜索框（>5 份才出现）。
    expect(
      _key(const ValueKey<String>('share-dest-draft-search')),
      findsNothing,
    );
    expect(find.text('本地分享清单草稿'), findsOneWidget);
    expect(find.text('新建清单草稿'), findsNothing);
    expect(
      _key(const ValueKey<String>('share-dest-new-draft-button')),
      findsOneWidget,
    );
    expect(find.text('雨天与旧书摊之间'), findsOneWidget);
    expect(find.text('下班后的三分钟散步'), findsOneWidget);
    expect(find.text('只适合在深夜看的几本'), findsOneWidget);
    expect(find.text('下一步：编辑清单'), findsNothing);
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('已选 2 本'), findsOneWidget);
    expect(find.text('添加到 3 个收藏夹'), findsNothing);
    expect(
      _key(const ValueKey<String>('share-dest-folder-想看短篇')),
      findsNothing,
    );
    // 右档初始未选任何草稿 → 保存禁用。
    expect(_isFilledEnabled(tester, _confirmPlaza), isFalse);
    expect(tester.takeException(), isNull);

    // 选已有草稿「雨天与旧书摊之间」→ 保存可用；再点一次取消 → 禁用；再点选回。
    const String rainyDraftKey = 'share-dest-draft-local-draft-rainy-bookstall';
    await tester.tap(_key(const ValueKey<String>(rainyDraftKey)));
    await tester.pumpAndSettle();
    expect(_isSelectedRow(tester, rainyDraftKey), isTrue);
    expect(_isFilledEnabled(tester, _confirmPlaza), isTrue);
    await tester.tap(_key(const ValueKey<String>(rainyDraftKey)));
    await tester.pumpAndSettle();
    expect(_isSelectedRow(tester, rainyDraftKey), isFalse);
    expect(_isFilledEnabled(tester, _confirmPlaza), isFalse);
    await tester.tap(_key(const ValueKey<String>(rainyDraftKey)));
    await tester.pumpAndSettle();
    expect(_isSelectedRow(tester, rainyDraftKey), isTrue);
    expect(_isFilledEnabled(tester, _confirmPlaza), isTrue);

    // 切回左档：左档的收藏夹选择还在（筛选仍停在「作者收藏」，计数跨分组保留）
    await tester.tap(_key(_sheetLocalTab));
    await tester.pumpAndSettle();
    expect(find.text('添加到 3 个收藏夹'), findsOneWidget);
    expect(find.text('已选 2 本'), findsOneWidget);
    expect(
      _key(const ValueKey<String>('share-dest-folder-南屿的雨夜')),
      findsOneWidget,
    );

    // 再切回右档：右档的草稿选择也还在
    await tester.tap(_key(_sheetPlazaTab));
    await tester.pumpAndSettle();
    expect(_isSelectedRow(tester, rainyDraftKey), isTrue);
    expect(_isFilledEnabled(tester, _confirmPlaza), isTrue);

    // 回左档，切到「全部」，逐个取消收藏夹选择 → N=0，主按钮禁用
    await tester.tap(_key(_sheetLocalTab));
    await tester.pumpAndSettle();
    await tester.tap(_key(const ValueKey<String>('share-dest-group-all')));
    await tester.pumpAndSettle();
    for (final String name in <String>['想看短篇', '睡前读物', '雨天书单']) {
      await _tapSheetFolder(tester, name);
    }
    expect(find.text('添加到 0 个收藏夹'), findsOneWidget);
    expect(_isFilledEnabled(tester, _confirmLocal), isFalse);
    expect(find.text('已选 2 本'), findsOneWidget);

    // 取消（点遮罩）：不产生反馈，选择页的已选保留
    await _dismissSheetByBarrier(tester);
    expect(find.textContaining('已添加'), findsNothing);
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(find.text('选择作品'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('左档确认：「已添加 N 本到 M 个收藏夹」反馈 + 退出多选；再开为默认态（未写入）', (
    WidgetTester tester,
  ) async {
    await _setViewport(tester, const Size(390, 844));
    await _openMyLists(tester);
    await _openPickItems(tester);
    await _tapPickItem(tester, '猫与旧书店');
    await _tapPickItem(tester, '雨夜慢车');
    await _openSheet(tester);
    await _tapSheetFolder(tester, '睡前读物');
    expect(find.text('添加到 2 个收藏夹'), findsOneWidget);

    await tester.tap(_key(_confirmLocal));
    await tester.pumpAndSettle();

    // 反馈 + 退出多选
    expect(_key(_sheetLocalTab), findsNothing);
    expect(find.text('已添加 2 本到 2 个收藏夹'), findsOneWidget);
    expect(find.text('选择作品'), findsOneWidget);
    expect(find.text('已选 0 项'), findsOneWidget);
    expect(_isFilledEnabled(tester, _pickAdd), isFalse);
    expect(_isSelectedRow(tester, 'pick-item-猫与旧书店'), isFalse);
    expect(_isSelectedRow(tester, 'pick-item-雨夜慢车'), isFalse);
    expect(tester.takeException(), isNull);

    // 再选 2 项打开：回到默认态（只有默认 1 个夹选中），说明预览没写收藏
    await _tapPickItem(tester, '猫与旧书店');
    await _tapPickItem(tester, '雨夜慢车');
    await _openSheet(tester);
    expect(find.text('添加到 1 个收藏夹'), findsOneWidget);
    expect(_isSelectedRow(tester, 'share-dest-folder-想看短篇'), isTrue);
    expect(_isSelectedRow(tester, 'share-dest-folder-睡前读物'), isFalse);

    // 取消并返回我的清单：草稿数量不变，没有新增卡片
    await _dismissSheetByBarrier(tester);
    await tester.tap(find.byTooltip('返回我的清单'));
    await tester.pumpAndSettle();
    expect(find.text('我的清单'), findsOneWidget);
    expect(find.text('共 3 份'), findsOneWidget);
    expect(find.text('雨天与旧书摊之间'), findsOneWidget);
  });

  testWidgets('取消不写入：遮罩/返回/下滑都不产生反馈；待新建收藏夹不落盘；选择保留', (
    WidgetTester tester,
  ) async {
    await _setViewport(tester, const Size(390, 844));
    await _openMyLists(tester);
    await _openPickItems(tester);
    await _tapPickItem(tester, '猫与旧书店');
    await _tapPickItem(tester, '雨夜慢车');
    await _openSheet(tester);

    // 左档：加选 1 个 + 新建 1 个（待新建并自动选中）→ 按钮 3
    await _tapSheetFolder(tester, '睡前读物');
    await tester.ensureVisible(_key(_newFolderField));
    await tester.pumpAndSettle();
    await tester.enterText(_key(_newFolderField), '冬夜书单');
    await tester.tap(_key(_createFolder));
    await tester.pumpAndSettle();
    expect(find.text('添加到 3 个收藏夹'), findsOneWidget);
    expect(
      _key(const ValueKey<String>('share-dest-folder-冬夜书单')),
      findsOneWidget,
    );
    expect(find.textContaining('已加入待新建'), findsOneWidget);
    expect(find.text('「冬夜书单」已加入待新建，确认后才会创建'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // ① 遮罩关闭：无反馈；已选保留、选中未被清空
    await _dismissSheetByBarrier(tester);
    expect(find.textContaining('已添加'), findsNothing);
    expect(find.textContaining('已存入本地草稿'), findsNothing);
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(_isSelectedRow(tester, 'pick-item-猫与旧书店'), isTrue);
    expect(_isSelectedRow(tester, 'pick-item-雨夜慢车'), isTrue);

    // 重开：回到默认态（1 个夹），「冬夜书单」没有留下
    await _openSheet(tester);
    expect(find.text('添加到 1 个收藏夹'), findsOneWidget);
    expect(
      _key(const ValueKey<String>('share-dest-folder-冬夜书单')),
      findsNothing,
    );
    expect(_isSelectedRow(tester, 'share-dest-folder-睡前读物'), isFalse);
    expect(find.text('冬夜书单'), findsNothing);

    // ② 系统返回键关闭：同样无反馈、选择保留、不落任何东西
    await _tapSheetFolder(tester, '城市散步');
    expect(find.text('添加到 2 个收藏夹'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_key(_sheetLocalTab), findsNothing);
    expect(find.textContaining('已添加'), findsNothing);
    expect(find.text('已选 2 项'), findsOneWidget);

    // 重开仍是默认 1 个夹
    await _openSheet(tester);
    expect(find.text('添加到 1 个收藏夹'), findsOneWidget);

    // ③ 下滑关闭（拖把手）：无反馈、选择保留
    await _tapSheetFolder(tester, '睡前读物');
    expect(find.text('添加到 2 个收藏夹'), findsOneWidget);
    await tester.drag(_key(_handle), const Offset(0, 500));
    await tester.pumpAndSettle();
    expect(_key(_sheetLocalTab), findsNothing, reason: '下滑应关闭浮层');
    expect(find.textContaining('已添加'), findsNothing);
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 返回我的清单：草稿仍是 3 份，没有「冬夜书单」之类的写入痕迹
    await tester.tap(find.byTooltip('返回我的清单'));
    await tester.pumpAndSettle();
    expect(find.text('我的清单'), findsOneWidget);
    expect(find.text('共 3 份'), findsOneWidget);
    expect(find.textContaining('冬夜书单'), findsNothing);
  });

  testWidgets('右档保存（底部新建清单）→ 回到我的清单草稿栏；不直接进编辑器', (
    WidgetTester tester,
  ) async {
    await _setViewport(tester, const Size(390, 844));
    await _openMyLists(tester);
    await _openPickItems(tester);
    await _tapPickItem(tester, '猫与旧书店');
    await _tapPickItem(tester, '雨夜慢车');
    await _openSheet(tester);

    await tester.tap(_key(_sheetPlazaTab));
    await tester.pumpAndSettle();
    expect(find.text('新建清单草稿'), findsNothing);
    expect(_isFilledEnabled(tester, _confirmPlaza), isFalse);
    expect(_key(const ValueKey<String>('share-dest-draft-new')), findsNothing);

    // 点底部「新建清单」→ 展开输入并自动聚焦。
    final Finder newDraftEntry = _key(
      const ValueKey<String>('share-dest-new-draft-button'),
    );
    await tester.ensureVisible(newDraftEntry);
    await tester.pumpAndSettle();
    await tester.tap(newDraftEntry);
    await tester.pumpAndSettle();
    final Finder newDraftField = _key(
      const ValueKey<String>('share-dest-new-draft-field'),
    );
    expect(newDraftField, findsOneWidget);
    final EditableText draftEditable = tester.widget(
      find.descendant(of: newDraftField, matching: find.byType(EditableText)),
    );
    expect(draftEditable.focusNode.hasFocus, isTrue, reason: '点新建应自动进入输入状态');
    await tester.enterText(newDraftField, '周末书单');
    await tester.tap(_key(const ValueKey<String>('share-dest-create-draft')));
    await tester.pumpAndSettle();
    expect(
        _key(const ValueKey<String>('share-dest-draft-new')), findsOneWidget);
    expect(find.text('将新建 · 保存后创建'), findsOneWidget);
    expect(_isFilledEnabled(tester, _confirmPlaza), isTrue);

    // 保存 → 直接回「我的清单」草稿栏（不经过编辑器），新草稿进入列表。
    await tester.tap(_key(_confirmPlaza));
    await tester.pumpAndSettle();
    expect(find.text('我的清单'), findsOneWidget);
    expect(_key(const ValueKey<String>('editor-title-field')), findsNothing);
    expect(find.text('已保存到新清单「周末书单」'), findsOneWidget);
    expect(find.text('共 4 份'), findsOneWidget);
    expect(find.text('周末书单'), findsOneWidget);
    expect(find.text('2 条 · 全年龄可见 2 条'), findsOneWidget);
    expect(find.textContaining('仅本机'), findsNWidgets(4));
    expect(tester.takeException(), isNull);

    // 新草稿卡仍可点进编辑器（保存不等于失去编辑入口）。
    await tester.tap(find.text('周末书单'));
    await tester.pumpAndSettle();
    _expectOnEditor(tester, reason: '点新草稿卡应进入编辑器');
    await _popTopRoute(tester);
    expect(find.text('我的清单'), findsOneWidget);
    expect(find.text('周末书单'), findsOneWidget);
  });

  testWidgets('右档保存（已有草稿）→ 合并后回到草稿栏；不直接进编辑器', (
    WidgetTester tester,
  ) async {
    await _setViewport(tester, const Size(390, 844));
    await _openMyLists(tester);
    await _openPickItems(tester);
    await _tapPickItem(tester, '北境旅人');
    await _tapPickItem(tester, '星星落下的夜晚');
    await _openSheet(tester);

    await tester.tap(_key(_sheetPlazaTab));
    await tester.pumpAndSettle();
    // 选已有草稿「雨天与旧书摊之间」。
    await tester.tap(
      _key(
        const ValueKey<String>(
          'share-dest-draft-local-draft-rainy-bookstall',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      _isSelectedRow(
        tester,
        'share-dest-draft-local-draft-rainy-bookstall',
      ),
      isTrue,
    );
    await tester.tap(_key(_confirmPlaza));
    await tester.pumpAndSettle();

    // 保存 → 直接回草稿栏：原草稿被合并（5 + 2 = 7 条），份数仍是 3；未进编辑器。
    expect(find.text('我的清单'), findsOneWidget);
    expect(_key(const ValueKey<String>('editor-title-field')), findsNothing);
    expect(find.text('已保存到本地草稿「雨天与旧书摊之间」'), findsOneWidget);
    expect(find.text('共 3 份'), findsOneWidget);
    expect(find.text('雨天与旧书摊之间'), findsOneWidget);
    expect(find.text('7 条 · 全年龄可见 7 条'), findsOneWidget);
    expect(find.text('雨天适合重读的六本旧书'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空态：草稿 / 已发布为空时有轻量空态与「新建清单」入口', (
    WidgetTester tester,
  ) async {
    await _setViewport(tester, const Size(390, 844));
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildSharePlazaTheme(Brightness.light),
        home: const MyListsPage(
          key: ValueKey<String>('my-lists-empty-all'),
          drafts: <MyListEntry>[],
          published: <MyListEntry>[],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('还没有本地草稿'), findsOneWidget);
    expect(find.text('草稿仅存本机，不占用发布额度'), findsOneWidget);
    expect(find.text('共 0 份'), findsOneWidget);
    expect(_key(_emptyCreate), findsOneWidget);
    expect(_key(_listCreate), findsNothing, reason: '空态只留一个主按钮，不重复');
    expect(tester.takeException(), isNull);

    // 空态可直接新建 → 选择作品；返回后仍是空态
    await tester.tap(_key(_emptyCreate));
    await tester.pumpAndSettle();
    expect(find.text('选择作品'), findsOneWidget);
    await tester.tap(find.byTooltip('返回我的清单'));
    await tester.pumpAndSettle();
    expect(find.text('还没有本地草稿'), findsOneWidget);

    // 已发布也为空
    await tester.tap(_key(_publishedTab));
    await tester.pumpAndSettle();
    expect(find.text('还没有发布到广场的清单'), findsOneWidget);
    expect(find.text('共 0 份'), findsOneWidget);
    expect(_key(_emptyCreate), findsOneWidget);

    // 只注入已发布为空：草稿仍有内容，已发布空态也可新建 → 直接到选作品
    await tester.pumpWidget(
      MaterialApp(
        key: const ValueKey<String>('app-published-empty'),
        debugShowCheckedModeBanner: false,
        theme: buildSharePlazaTheme(Brightness.light),
        home: const MyListsPage(
          key: ValueKey<String>('my-lists-published-empty'),
          published: <MyListEntry>[],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('雨天与旧书摊之间'), findsOneWidget);
    expect(find.text('共 3 份'), findsOneWidget);
    await tester.tap(_key(_publishedTab));
    await tester.pumpAndSettle();
    expect(find.text('还没有发布到广场的清单'), findsOneWidget);
    expect(_key(_listCreate), findsNothing);
    expect(_key(_emptyCreate), findsOneWidget);
    await tester.tap(_key(_emptyCreate));
    await tester.pumpAndSettle();
    expect(find.text('选择作品'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('360 / 320 不溢出：我的清单 → 选作品 → 两档浮层（含新建夹）→ 键盘弹起 → 取消返回', (
    WidgetTester tester,
  ) async {
    for (final Size size in const <Size>[Size(360, 800), Size(320, 800)]) {
      await _setViewport(tester, size);
      // 每轮换 key，强制重建整棵树。
      await tester.pumpWidget(SharePlazaPreviewApp(key: ValueKey<Size>(size)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size 广场首屏不应溢出');

      // 我的清单（草稿 + 已发布）：顶栏入口已移除，从侧栏快捷入口进入。
      await _openMyListsFromDrawer(tester);
      expect(find.text('我的清单'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size 我的清单不应溢出');
      await tester.scrollUntilVisible(
        _key(const ValueKey<String>('my-list-card-local-draft-late-night')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size 草稿栏滚动不应溢出');
      await tester.tap(_key(_publishedTab));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size 已发布栏不应溢出');
      await tester.tap(_key(_draftsTab));
      await tester.pumpAndSettle();

      // 新建清单 → 选择作品
      await tester.tap(_key(_listCreate));
      await tester.pumpAndSettle();
      expect(find.text('选择作品'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size 选择作品首屏不应溢出');
      await _tapPickItem(tester, '猫与旧书店');
      await _tapPickItem(tester, '雨夜慢车');
      expect(find.text('已选 2 项'), findsOneWidget);
      await tester.tap(_key(_pickAdd));
      await tester.pumpAndSettle();
      expect(_key(_sheetLocalTab), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size 左档浮层不应溢出');

      // 新建收藏夹：输入 + 新建并选中（待新建行出现也不溢出）
      await tester.ensureVisible(_key(_newFolderField));
      await tester.pumpAndSettle();
      await tester.enterText(_key(_newFolderField), '冬夜书单');
      await tester.tap(_key(_createFolder));
      await tester.pumpAndSettle();
      expect(find.text('添加到 2 个收藏夹'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size 新建收藏夹后不应溢出');

      // 右档
      await tester.tap(_key(_sheetPlazaTab));
      await tester.pumpAndSettle();
      final Finder newDraftEntry = _key(
        const ValueKey<String>('share-dest-new-draft-button'),
      );
      await tester.ensureVisible(newDraftEntry);
      await tester.pumpAndSettle();
      await tester.tap(newDraftEntry);
      await tester.pumpAndSettle();
      expect(
        _key(const ValueKey<String>('share-dest-new-draft-field')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull, reason: '$size 右档浮层不应溢出');

      // 键盘弹起（模拟 300 高 IME）：右档 / 左档都不溢出
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size 键盘弹起时右档不应溢出');
      await tester.tap(_key(_sheetLocalTab));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size 键盘弹起时左档不应溢出');
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size 键盘收起后不应溢出');

      // 取消浮层（点遮罩）→ 返回选择页 → 返回我的清单
      await _dismissSheetByBarrier(tester);
      expect(find.text('已选 2 项'), findsOneWidget);
      await tester.tap(find.byTooltip('返回我的清单'));
      await tester.pumpAndSettle();
      expect(find.text('我的清单'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size 返回我的清单不应溢出');
    }
  });

  testWidgets('320 空态不溢出；深色模式主路径不破版', (WidgetTester tester) async {
    await _setViewport(tester, const Size(320, 800));

    // 320 空态
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildSharePlazaTheme(Brightness.light),
        home: const MyListsPage(
          key: ValueKey<String>('my-lists-empty-320'),
          drafts: <MyListEntry>[],
          published: <MyListEntry>[],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('还没有本地草稿'), findsOneWidget);
    expect(_key(_emptyCreate), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '320 空态不应溢出');
    await tester.tap(_key(_publishedTab));
    await tester.pumpAndSettle();
    expect(find.text('还没有发布到广场的清单'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '320 已发布空态不应溢出');

    // 深色模式：用同一套主题（dark）跑 我的清单 → 选作品 → 浮层两档
    await tester.pumpWidget(
      MaterialApp(
        key: const ValueKey<String>('app-dark'),
        debugShowCheckedModeBanner: false,
        theme: buildSharePlazaTheme(Brightness.dark),
        home: const MyListsPage(key: ValueKey<String>('my-lists-dark')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('我的清单'), findsOneWidget);
    expect(find.text('雨天与旧书摊之间'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '深色我的清单不应破版');
    await tester.tap(_key(_listCreate));
    await tester.pumpAndSettle();
    await _tapPickItem(tester, '猫与旧书店');
    await _tapPickItem(tester, '雨夜慢车');
    await tester.tap(_key(_pickAdd));
    await tester.pumpAndSettle();
    expect(_key(_sheetLocalTab), findsOneWidget);
    expect(find.text('添加到 1 个收藏夹'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '深色左档浮层不应破版');
    await tester.tap(_key(_sheetPlazaTab));
    await tester.pumpAndSettle();
    expect(
      _key(const ValueKey<String>('share-dest-new-draft-button')),
      findsOneWidget,
    );
    await tester.tap(
      _key(const ValueKey<String>('share-dest-new-draft-button')),
    );
    await tester.pumpAndSettle();
    expect(
      _key(const ValueKey<String>('share-dest-new-draft-field')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull, reason: '深色右档浮层不应破版');
  });
}
