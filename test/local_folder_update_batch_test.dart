/// 批量「更新卡片信息」的**结果汇总口径**（`main_favorites_page.dart` 的
/// `buildLocalFolderBatchUpdateSummary`）。
///
/// 为什么要单独钉住文案口径：多夹更新是"一次选 N 个夹、逐个开进度框、最后只弹
/// 一条 SnackBar"。用户在一条提示里必须立刻看懂"哪几个夹成了、哪几个没成、
/// 还有几个没跑"，而不是看到一串连弹框或者一个和实际不符的"已更新 0 条"。
///
/// 这里只测纯函数（不需要数据库/页面）；页面的"逐个夹弹进度框 + 取消即停止"
/// 流程由页面级测试覆盖。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/local_favorites_update.dart';
import 'package:picakeep/pages/favorites/main_favorites_page.dart';

LocalFavoriteUpdateReport _report({
  int total = 3,
  int updated = 0,
  int unsupported = 0,
  int failed = 0,
  bool cancelled = false,
  String? firstErrorMessage,
}) =>
    LocalFavoriteUpdateReport(
      total: total,
      updated: updated,
      unsupported: unsupported,
      failed: failed,
      cancelled: cancelled,
      firstErrorMessage: firstErrorMessage,
    );

void main() {
  test('两个夹都成功 → 报夹数与总条数', () {
    final summary = buildLocalFolderBatchUpdateSummary(<
        LocalFavoriteUpdateReport>[
      _report(total: 5, updated: 5),
      _report(total: 3, updated: 3),
    ]);
    expect(summary, '成功 2 个（共更新 8 条）');
  });

  test('成功 + 失败 → 分别报，并带第一条原因示例', () {
    final summary = buildLocalFolderBatchUpdateSummary(
      <LocalFavoriteUpdateReport>[
        _report(total: 4, updated: 4),
        _report(total: 2, updated: 1, failed: 1, firstErrorMessage: '网络错误'),
      ],
    );
    expect(summary, contains('成功 1 个（共更新 5 条）'));
    expect(summary, contains('失败 1 个'),
        reason: '有失败条目的夹按"失败"归类，哪怕它也有成功条目');
    expect(summary, contains('原因示例：网络错误'));
  });

  test('全部夹都没有可更新条目（空夹 / 来源不支持）→ 直接给事实', () {
    final summary = buildLocalFolderBatchUpdateSummary(<
        LocalFavoriteUpdateReport>[
      _report(total: 2, unsupported: 2),
      _report(total: 0),
    ]);
    expect(summary, '没有需要更新的条目');
  });

  test('取消后停止：已跑的夹 + 没跑的夹分别说明', () {
    // 第一个夹跑完就取消（report.cancelled）⇒ 剩下 2 个夹根本没跑。
    final summary = buildLocalFolderBatchUpdateSummary(
      <LocalFavoriteUpdateReport>[
        _report(total: 2, updated: 2, cancelled: true),
      ],
      unprocessedFolders: 2,
    );
    expect(summary, contains('成功 1 个（共更新 2 条）'));
    expect(summary, contains('已取消'));
    expect(summary, contains('2 个未处理'));
  });

  test('一开始就取消、没有任何更新 → 不写"成功 0 个"', () {
    final summary = buildLocalFolderBatchUpdateSummary(
      <LocalFavoriteUpdateReport>[
        _report(total: 2, cancelled: true),
      ],
      unprocessedFolders: 2,
    );
    expect(summary, contains('已取消更新'));
    expect(summary, isNot(contains('成功')));
    expect(summary, contains('2 个未处理'));
    expect(summary, contains('1 个没有可更新的条目'));
  });

  test('空输入 → "没有需要更新的条目"', () {
    expect(
      buildLocalFolderBatchUpdateSummary(<LocalFavoriteUpdateReport>[]),
      '没有需要更新的条目',
    );
  });

  test('只有失败、没有成功 → 仍报失败数（不能显示成"没有需要更新"）', () {
    final summary = buildLocalFolderBatchUpdateSummary(<
        LocalFavoriteUpdateReport>[
      _report(total: 2, failed: 2, firstErrorMessage: '超时'),
    ]);
    expect(summary, contains('成功 0 个'));
    expect(summary, contains('失败 1 个'));
    expect(summary, contains('原因示例：超时'));
  });
}