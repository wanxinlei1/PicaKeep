/// 「复制到收藏夹」底部面板的**多选 / 只选模式**契约。
///
/// 面板本体只有一个（`local_folder_copy_sheet.dart` 的 `_LocalFolderCopySheet`）：
/// 复制（写库）与「更新卡片信息」的多选目标（只选、不写库）共用同一套渲染。
/// 这里只用**注入的候选数据**（`LocalFolderTargetGroup` / `LocalFolderTargetFolder`）
/// 驱动只选模式 —— 面板不碰数据库、也不碰组服务，所以不需要 sqlite / App.init；
/// 写库路径（多目标逐夹串行、失败隔离）依赖真实库，留给页面级测试覆盖。
///
/// 守的几条行为：
/// 1. 多选：点行切换勾选（Checkbox 态跟着变），底栏按钮文案带实时选中数；
/// 2. 0 选中时底栏**禁用**（不是点了没反应）；
/// 3. 切组只改"看哪一组"，**不丢**已勾选的目标，确认时按候选顺序回传；
/// 4. 单选：点另一行会换目标、再点自己会取消（与复制面板既有单选行为一致）；
/// 5. 取消（点遮罩）返回 null（不返回空列表 —— 两者语义不同）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/operation_feedback.dart'
    show OperationFeedbackStatus;
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/pages/favorites/local_folder_copy_sheet.dart';

List<LocalFolderTargetGroup> _groups() => const <LocalFolderTargetGroup>[
      LocalFolderTargetGroup(id: 'g-default', label: '默认分组'),
      LocalFolderTargetGroup(id: 'g-jm', label: '禁漫'),
    ];

List<LocalFolderTargetFolder> _folders() => const <LocalFolderTargetFolder>[
      LocalFolderTargetFolder(
        folderName: 'A 夹',
        groupId: 'g-default',
        count: 12,
      ),
      LocalFolderTargetFolder(
        folderName: 'B 夹',
        groupId: 'g-default',
        count: 3,
      ),
      LocalFolderTargetFolder(
        folderName: 'C 夹',
        groupId: 'g-jm',
        count: 7,
      ),
    ];

Widget _host({
  required List<List<String>?> picked,
  bool multiSelect = true,
}) {
  return MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (context) => Center(
          child: ElevatedButton(
            onPressed: () async {
              final outcome = await showLocalFolderCopySheet(
                context,
                multiSelect: multiSelect,
                selectionOnly: true,
                title: '更新卡片信息',
                hint: '勾选要更新卡片信息的收藏夹（可多选）',
                confirmLabelBuilder: (count) => '更新选中的 $count 个',
                targetGroups: _groups(),
                targetFolders: _folders(),
              );
              picked.add(outcome?.targets);
            },
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
}

Future<void> _open(WidgetTester tester, List<List<String>?> picked,
    {bool multiSelect = true}) async {
  await tester.pumpWidget(_host(picked: picked, multiSelect: multiSelect));
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

FilledButton _submitButton(WidgetTester tester) =>
    tester.widget<FilledButton>(find.byType(FilledButton));

void main() {
  testWidgets('面板列出当前组的候选夹与全部分组页签', (tester) async {
    await _open(tester, <List<String>?>[]);

    expect(find.text('更新卡片信息'), findsOneWidget);
    expect(find.text('勾选要更新卡片信息的收藏夹（可多选）'), findsOneWidget);
    for (final label in <String>['默认分组', '禁漫']) {
      expect(find.text(label), findsOneWidget, reason: '分组页签「$label」应列出');
    }
    expect(find.text('A 夹'), findsOneWidget);
    expect(find.text('B 夹'), findsOneWidget);
    expect(find.text('C 夹'), findsNothing, reason: 'C 夹属于另一个分组，切组后才可见');
    // 多选态每行一颗勾选框：未勾时也看得见"这里能勾"。
    expect(find.byType(Checkbox), findsNWidgets(2));
  });

  testWidgets('0 选中时底栏禁用、文案给 0', (tester) async {
    await _open(tester, <List<String>?>[]);

    expect(find.text('更新选中的 0 个'), findsOneWidget);
    expect(_submitButton(tester).onPressed, isNull,
        reason: '0 选中必须禁用，不能让用户点了没反应');
  });

  testWidgets('勾选多个：勾选框态、底栏数字、回传顺序', (tester) async {
    final picked = <List<String>?>[];
    await _open(tester, picked);

    await tester.tap(find.text('A 夹'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('B 夹'));
    await tester.pumpAndSettle();

    expect(_submitButton(tester).onPressed, isNotNull);
    expect(find.text('更新选中的 2 个'), findsOneWidget);

    await tester.tap(find.text('更新选中的 2 个'));
    await tester.pumpAndSettle();

    expect(picked.single, <String>['A 夹', 'B 夹'],
        reason: '回传顺序取候选顺序（界面看到什么顺序就回什么顺序）');
    expect(find.text('更新卡片信息'), findsNothing, reason: '确认后应关闭面板');
  });

  testWidgets('切组不丢已勾选：多选是一组目标，切组只是浏览过滤', (tester) async {
    final picked = <List<String>?>[];
    await _open(tester, picked);

    await tester.tap(find.text('A 夹'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('禁漫'));
    await tester.pumpAndSettle();
    expect(find.text('C 夹'), findsOneWidget);
    await tester.tap(find.text('C 夹'));
    await tester.pumpAndSettle();
    // 回到默认组：A 夹的勾还在，按钮数字跨组累计。
    await tester.tap(find.text('默认分组'));
    await tester.pumpAndSettle();
    expect(find.text('更新选中的 2 个'), findsOneWidget);
    final checkboxes = tester.widgetList<Checkbox>(find.byType(Checkbox)).toList();
    expect(checkboxes.first.value, isTrue, reason: 'A 夹切组后仍应保持勾选');
    expect(checkboxes.last.value, isFalse, reason: '没勾过的 B 夹不能被顺带勾上');

    await tester.tap(find.text('更新选中的 2 个'));
    await tester.pumpAndSettle();
    expect(picked.single, <String>['A 夹', 'C 夹']);
  });

  testWidgets('单选模式：点另一行换目标，再点自己取消', (tester) async {
    final picked = <List<String>?>[];
    await _open(tester, picked, multiSelect: false);

    expect(find.byType(Checkbox), findsNothing, reason: '单选不出现勾选框');

    await tester.tap(find.text('A 夹'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('B 夹'));
    await tester.pumpAndSettle();
    expect(find.text('更新选中的 1 个'), findsOneWidget,
        reason: '单选换目标后仍只有 1 个');

    await tester.tap(find.text('B 夹'));
    await tester.pumpAndSettle();
    expect(_submitButton(tester).onPressed, isNull,
        reason: '再点已选中行 = 取消选择（与复制面板单选行为一致）');

    await tester.tap(find.text('A 夹'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('更新选中的 1 个'));
    await tester.pumpAndSettle();
    expect(picked.single, <String>['A 夹']);
  });

  testWidgets('点遮罩取消 → 返回 null（不是空列表）', (tester) async {
    final picked = <List<String>?>[];
    await _open(tester, picked);

    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    expect(picked.single, isNull);
    expect(find.text('更新卡片信息'), findsNothing);
  });

  testWidgets('默认不显示新建收藏夹区（allowCreateFolder 默认 false，既有调用零变化）',
      (tester) async {
    await _open(tester, <List<String>?>[]);

    expect(find.text('新收藏夹名称'), findsNothing);
    expect(find.text('新建并选中'), findsNothing);
    expect(find.byType(TextField), findsNothing);
  });

  group('复制结果汇总口径', () {
    FavoriteItem item(String target) => FavoriteItem(
          target: target,
          name: '条目 $target',
          coverPath: '',
          author: '',
          type: FavoriteType.jm,
          tags: const <String>[],
        );

    LocalFavoriteBatchResult batch(List<LocalFavoriteRelationResult> relations) =>
        LocalFavoriteBatchResult(relations);

    LocalFavoriteRelationResult relation(
      String folder,
      String target,
      LocalFavoriteAddStatus status, {
      String? error,
    }) =>
        LocalFavoriteRelationResult(
          folder,
          target,
          FavoriteType.jm,
          status,
          error: error,
        );

    test('单目标：与改版前文案逐字一致，旧访问器仍可用', () {
      final outcome = LocalFolderCopyOutcome.single(
        target: 'A 夹',
        result: batch(<LocalFavoriteRelationResult>[
          relation('A 夹', '1', LocalFavoriteAddStatus.added),
          relation('A 夹', '2', LocalFavoriteAddStatus.added),
          relation('A 夹', '3', LocalFavoriteAddStatus.alreadyPresent),
        ]),
        comics: <FavoriteItem>[item('1'), item('2'), item('3')],
      );
      expect(outcome.target, 'A 夹');
      expect(outcome.targets, <String>['A 夹']);
      expect(outcome.result.addedRelations, 2);
      expect(buildLocalFolderCopySummary(outcome), '已复制 2 本到「A 夹」');
    });

    test('单目标：全部已存在 / 有失败 / 单条失败', () {
      final allPresent = LocalFolderCopyOutcome.single(
        target: 'A 夹',
        result: batch(<LocalFavoriteRelationResult>[
          relation('A 夹', '1', LocalFavoriteAddStatus.alreadyPresent),
          relation('A 夹', '2', LocalFavoriteAddStatus.alreadyPresent),
        ]),
        comics: <FavoriteItem>[item('1'), item('2')],
      );
      expect(buildLocalFolderCopySummary(allPresent), '「A 夹」中已有这 2 本');

      final failed = LocalFolderCopyOutcome.single(
        target: 'A 夹',
        result: batch(<LocalFavoriteRelationResult>[
          relation('A 夹', '1', LocalFavoriteAddStatus.failed, error: '网络错误'),
        ]),
        comics: <FavoriteItem>[item('1')],
      );
      expect(buildLocalFolderCopySummary(failed), '有 1 本复制到「A 夹」失败，请重试');
    });

    test('多目标：新增 / 已存在 / 整个夹抛异常都计入汇总', () {
      final outcome = LocalFolderCopyOutcome.multi(
        selectedOnly: false,
        targets: const <String>['A 夹', 'B 夹'],
        results: <String, LocalFavoriteBatchResult>{
          'A 夹': batch(<LocalFavoriteRelationResult>[
            relation('A 夹', '1', LocalFavoriteAddStatus.added),
            relation('A 夹', '2', LocalFavoriteAddStatus.added),
            relation('A 夹', '3', LocalFavoriteAddStatus.alreadyPresent),
          ]),
        },
        targetFailures: const <String, String>{'B 夹': '磁盘已满'},
        comics: <FavoriteItem>[item('1'), item('2'), item('3')],
      );
      final summary = buildLocalFolderCopySummary(outcome);
      expect(summary, contains('新增 2 本到 2 个收藏夹'));
      expect(summary, contains('已存在 1 本'));
      expect(summary, contains('失败 3 本'),
          reason: '整个夹写入抛异常时，该夹涉及的 3 本都要算失败');
      expect(summary, contains('原因示例：磁盘已满'));
    });

    test('多目标：全部已存在时给出"都已有"而不是"复制 0 本"', () {
      final outcome = LocalFolderCopyOutcome.multi(
        selectedOnly: false,
        targets: const <String>['A 夹', 'B 夹'],
        results: <String, LocalFavoriteBatchResult>{
          'A 夹': batch(<LocalFavoriteRelationResult>[
            relation('A 夹', '1', LocalFavoriteAddStatus.alreadyPresent),
          ]),
          'B 夹': batch(<LocalFavoriteRelationResult>[
            relation('B 夹', '1', LocalFavoriteAddStatus.alreadyPresent),
          ]),
        },
        targetFailures: const <String, String>{},
        comics: <FavoriteItem>[item('1')],
      );
      expect(
        buildLocalFolderCopySummary(outcome),
        '选中的 2 个收藏夹里都已有这 2 本',
      );
    });

    test('verb 可配：添加口径文案；默认仍为复制（既有调用零回归）', () {
      final completed = LocalFolderCopyOutcome.multi(
        selectedOnly: false,
        targets: const <String>['A 夹', 'B 夹'],
        results: <String, LocalFavoriteBatchResult>{
          'A 夹': batch(<LocalFavoriteRelationResult>[
            relation('A 夹', '1', LocalFavoriteAddStatus.added),
            relation('A 夹', '2', LocalFavoriteAddStatus.added),
          ]),
          'B 夹': batch(<LocalFavoriteRelationResult>[
            relation('B 夹', '1', LocalFavoriteAddStatus.added),
            relation('B 夹', '2', LocalFavoriteAddStatus.alreadyPresent),
          ]),
        },
        comics: <FavoriteItem>[item('1'), item('2')],
      );
      expect(completed.addedRelations, 3);
      expect(completed.alreadyPresentRelations, 1);
      expect(completed.failedRelations, 0);
      expect(completed.allCompleted, isTrue);
      expect(buildLocalFolderCopySummary(completed, verb: '添加'),
          '已添加 3 本到 2 个收藏夹（另有 1 本已存在）');
      expect(buildLocalFolderCopySummary(completed),
          '已复制 3 本到 2 个收藏夹（另有 1 本已存在）',
          reason: '默认动词仍为「复制」，既有调用文案不回归');

      final allPresent = LocalFolderCopyOutcome.single(
        target: 'A 夹',
        result: batch(<LocalFavoriteRelationResult>[
          relation('A 夹', '1', LocalFavoriteAddStatus.alreadyPresent),
        ]),
        comics: <FavoriteItem>[item('1')],
      );
      expect(allPresent.allCompleted, isTrue,
          reason: '全部已存在也算 allCompleted（与原 allCompleted 语义一致）');
      expect(buildLocalFolderCopySummary(allPresent, verb: '添加'),
          '「A 夹」中已有这 1 本');
    });

    test('整夹异常：failedRelations 按 comics 折算、allCompleted=false', () {
      final outcome = LocalFolderCopyOutcome.multi(
        selectedOnly: false,
        targets: const <String>['A 夹', 'B 夹'],
        results: <String, LocalFavoriteBatchResult>{
          'A 夹': batch(<LocalFavoriteRelationResult>[
            relation('A 夹', '1', LocalFavoriteAddStatus.added),
          ]),
        },
        targetFailures:
            const <String, String>{'B 夹': '无法创建「B 夹」：数据库忙'},
        comics: <FavoriteItem>[item('1'), item('2')],
      );
      expect(outcome.failedRelations, 2,
          reason: '整夹异常：该夹涉及的 2 本都计失败');
      expect(outcome.allCompleted, isFalse);
      expect(
          buildLocalFolderCopySummary(outcome, verb: '添加'),
          '添加完成：新增 1 本到 2 个收藏夹，已存在 0 本，失败 2 本。'
          '原因示例：无法创建「B 夹」：数据库忙');
    });

    test('反馈状态口径：全部已存在为 existing（不是 partial）、失败/部分/成功', () {
      LocalFolderCopyOutcome outcomeOf(List<LocalFavoriteRelationResult> rels) =>
          LocalFolderCopyOutcome.multi(
            selectedOnly: false,
            targets: const <String>['A 夹'],
            results: <String, LocalFavoriteBatchResult>{
              'A 夹': batch(rels),
            },
            comics: <FavoriteItem>[item('1')],
          );

      expect(
        localFolderCopyOutcomeStatus(outcomeOf(<LocalFavoriteRelationResult>[
          relation('A 夹', '1', LocalFavoriteAddStatus.alreadyPresent),
        ])),
        OperationFeedbackStatus.existing,
        reason: '全部已存在（含「有跳过条目」提示）是 existing，不能退化成 partial',
      );
      expect(
        localFolderCopyOutcomeStatus(outcomeOf(<LocalFavoriteRelationResult>[
          relation('A 夹', '1', LocalFavoriteAddStatus.failed, error: '磁盘已满'),
        ])),
        OperationFeedbackStatus.failed,
      );
      expect(
        localFolderCopyOutcomeStatus(outcomeOf(<LocalFavoriteRelationResult>[
          relation('A 夹', '1', LocalFavoriteAddStatus.added),
          relation('A 夹', '2', LocalFavoriteAddStatus.failed, error: '磁盘已满'),
        ])),
        OperationFeedbackStatus.partial,
      );
      expect(
        localFolderCopyOutcomeStatus(outcomeOf(<LocalFavoriteRelationResult>[
          relation('A 夹', '1', LocalFavoriteAddStatus.added),
        ])),
        OperationFeedbackStatus.success,
      );
    });
  });
}
