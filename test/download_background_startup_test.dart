import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
      'startup network events and a fast background transition cannot overwrite the unread disk queue',
      () async {
    final dir = await Directory.systemTemp.createTemp('pk44_unread_queue_');
    final provider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(dir.path);
    await App.init(dataPathOverride: p.join(dir.path, 'app'));
    final queue = File(p.join(dir.path, 'download', 'download_queue.json'));
    await queue.parent.create(recursive: true);
    final target = <String, String>{
      'root': p.join(dir.path, 'pixiv'),
      'libraryId': 'saved-library',
      'folderId': 'saved-folder',
    };
    final original = jsonEncode([
      {
        'sourceKey': 'pixiv',
        'pixivJson': {'id': '7788', 'title': 'Pending work', 'pageCount': 3},
        'target': target,
        'baseName': 'Pending work-7788',
        'operationId': 'saved-operation',
        'currentPage': 1,
        'paused': false,
      }
    ]);
    await queue.writeAsString(original, flush: true);
    final manager = OnlineDownloadManager.instance;
    try {
      manager.handleDownloadNetworkChanged(false);
      manager.handleDownloadNetworkChanged(true);
      await manager.persistQueue();
      expect(await queue.readAsString(), original);
      await manager.loadQueue();
      final task = manager.tasks.single;
      expect(task.pixivTarget, target);
      expect(task.pixivOperationId, 'saved-operation');
      expect(task.pixivBaseName, 'Pending work-7788');
      expect(task.paused, isTrue);
      expect(await queue.readAsString(), original);
      manager.removeAll([task.id]);
      await manager.persistQueue();
      expect(jsonDecode(await queue.readAsString()), isEmpty,
          reason: 'After loading, an intentional clear must still persist');
    } finally {
      manager.removeAll(manager.tasks.map((t) => t.id).toList());
      await manager.persistQueue();
      PathProviderPlatform.instance = provider;
      await dir.delete(recursive: true);
    }
  });

  _ehPauseCancellationTests();
}

// ─────────────────────────────────────────────────────────────────────────────
// 003：EH 下载暂停后卡死与条目丢失
//
// 三个症状（圆圈叉号 / 无重试按钮 / 重启丢条目）是同一个根因的三面：任务在
// 「暂停 → 立即继续 → 收尾」的窗口里被误置为终态 cancelled。旧判定读的是
// catch 执行瞬间的 task.paused / waitingForNetwork，而 resumeOne 早已把它们
// 清回 false，于是暂停被当成用户取消。修复引入不会被 resume 清除的 pauseEpoch
// 快照，判定改为「运行期间是否发生过暂停」。
// ─────────────────────────────────────────────────────────────────────────────

/// 删除临时根，容忍「清理时还有在途写盘」。
///
/// `removeAll` / `loadQueue` 会 `unawaited(_saveQueue())`，队列写盘是
/// 「写 `.tmp` → rename」两步，落点与夹具的 `dir.delete(recursive: true)`
/// 存在竞态：Windows 上 rename 刚落地、句柄刚释放，删除就会拿到
/// `FileSystemException(目录不是空的, errno 145)`。这不是产品缺陷，写盘本身
/// 是串行且最终一致的；夹具要做的只是等它收尾，否则断言结果会被删除异常盖掉。
///
/// 已有用例（`startup network events …`）在 finally 里 `await persistQueue()`
/// 之后再删，因此不受影响；这里同样先 flush 一遍再删。
Future<void> _deleteTempRoot(Directory dir) async {
  for (var attempt = 0; attempt < 5; attempt++) {
    try {
      await dir.delete(recursive: true);
      return;
    } on FileSystemException {
      if (attempt == 4) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 50 * (attempt + 1)));
    }
  }
}

Gallery _gallery003(String gid) => Gallery(
      'Paused work $gid',
      'doujinshi',
      '2026-10-13 00:00',
      'Author',
      4.5,
      '4.5',
      '',
      const {
        'language': ['chinese']
      },
      const [],
      null,
      false,
      'https://e-hentai.org/g/$gid/abcdef123456/',
      '20',
      20,
      const [],
      'jpg',
      1200,
      null,
    );

void _ehPauseCancellationTests() {
  // `App.init` must NOT be called again here: `App.cachePath` / `App.dataPath`
  // are `static late final`, so a second init throws `LateInitializationError`.
  // The managers below are built with an explicit `downloadRoot`, so they never
  // read App paths; the `App.init` at the top of `main()` already covers the
  // whole file.
  Future<T> withTempRoot<T>(
      String tag, Future<T> Function(String root) body) async {
    final dir = await Directory.systemTemp.createTemp("pk003_${tag}_");
    final provider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(dir.path);
    try {
      return await body(p.join(dir.path, 'download'));
    } finally {
      PathProviderPlatform.instance = provider;
      await _deleteTempRoot(dir);
    }
  }

  test('EH 取消任务带进度时写盘并原样读回（取消态不再被过滤掉）', () async {
    await withTempRoot('eh_queue', (root) async {
      final manager = OnlineDownloadManager.forTesting(downloadRoot: root);
      addTearDown(manager.version.dispose);
      try {
        await manager.enqueueEhentai(_gallery003('1000001'));
        final task = manager.tasks.single;
        // 真实断点：暂停时会话已下了 5 页，随后被（误）判取消。
        task
          ..paused = true
          ..currentPage = 5
          ..cancelled = true;
        await manager.persistQueue();

        final queue = File(p.join(root, 'download_queue.json'));
        final saved = jsonDecode(await queue.readAsString()) as List;
        expect(saved, hasLength(1), reason: '有可恢复进度的取消任务必须留在队列文件里');
        expect(saved.single['currentPage'], 5);
        expect(saved.single['cancelled'], isTrue);
      } finally {
        manager.removeAll(manager.tasks.map((t) => t.id).toList());
        await manager.persistQueue();
      }
    });
  });

  test('重启后取消任务仍在列表且状态不漂移，无进度的主动取消仍被清理', () async {
    await withTempRoot('eh_restart', (root) async {
      final first = OnlineDownloadManager.forTesting(downloadRoot: root);
      addTearDown(first.version.dispose);
      await first.enqueueEhentai(_gallery003('1000002'));
      final kept = first.tasks.single;
      kept
        ..paused = true
        ..currentPage = 7
        ..cancelled = true;
      // 一页都没下就被取消：不该在队列文件里留下噪音。
      await first.enqueueEhentai(_gallery003('1000003'));
      final dropped = first.tasks.firstWhere((t) => !identical(t, kept));
      dropped
        ..paused = true
        ..cancelled = true;
      await first.persistQueue();

      final second = OnlineDownloadManager.forTesting(downloadRoot: root);
      addTearDown(second.version.dispose);
      await second.loadQueue();
      final restored = second.tasks.single;
      expect(restored.taskId, '1000002-abcdef123456');
      expect(restored.currentPage, 7);
      expect(restored.cancelled, isTrue, reason: '取消态必须往返，否则重启后图标与语义都会漂移');
      expect(restored.paused, isTrue, reason: '重启后不自动开跑，这是既有正确行为');
      expect(restored.completed, isFalse);

      second.removeAll(second.tasks.map((t) => t.id).toList());
      await second.persistQueue();
      first.removeAll(first.tasks.map((t) => t.id).toList());
      await first.persistQueue();
    });
  });

  test('暂停 → 立即继续 → 收尾：cancelled 不被置位（修复核心竞态）', () async {
    await withTempRoot('eh_race', (root) async {
      final manager = OnlineDownloadManager.forTesting(downloadRoot: root);
      addTearDown(manager.version.dispose);
      try {
        await manager.enqueueEhentai(_gallery003('1000004'));
        final task = manager.tasks.single;
        // runner 起跑：快照本次运行的暂停凭据。
        final runSnapshot = manager.pauseEpochSnapshotFor(task);
        // 用户点暂停 → 点继续。这一段就是缺陷窗口：resumeOne 之后 paused 已是
        // false，旧判定会据此认定「用户取消」。
        manager.pauseOne(task.id);
        manager.resumeOne(task.id);
        expect(task.paused, isFalse);
        expect(task.cancelled, isFalse);
        // 收尾时抛出 _OnlineDownloadCancelled（页级吞错汇总后的那一次）。
        manager.settleInterruptionForTest(task, runSnapshot);
        expect(task.cancelled, isFalse, reason: '运行期间发生过暂停，收尾不得判为取消');
      } finally {
        manager.removeAll(manager.tasks.map((t) => t.id).toList());
        await manager.persistQueue();
      }
    });
  });

  test('反向对照：运行期间未暂停时，收尾仍判取消（修复不是万能放行）', () async {
    await withTempRoot('eh_direct', (root) async {
      final manager = OnlineDownloadManager.forTesting(downloadRoot: root);
      addTearDown(manager.version.dispose);
      try {
        await manager.enqueueEhentai(_gallery003('1000005'));
        final task = manager.tasks.single;
        final runSnapshot = manager.pauseEpochSnapshotFor(task);
        // 没有任何暂停发生，收尾就是真实的取消语义。
        manager.settleInterruptionForTest(task, runSnapshot);
        expect(task.cancelled, isTrue);
      } finally {
        manager.removeAll(manager.tasks.map((t) => t.id).toList());
        await manager.persistQueue();
      }
    });
  });
}
