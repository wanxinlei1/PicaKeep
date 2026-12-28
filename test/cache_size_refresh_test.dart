/// 011：缓存管理「清除缓存」后小计不刷新 + 刷新被并发闸门静默吞掉。
///
/// 覆盖 [CacheSizeRefreshController] 的三条契约：
/// * **总占用与七项小计来自同一次扫描**（原 bug 是总占用被乐观归零、小计没动）；
/// * **闸门命中时不是丢弃而是排队一次补跑**（原 bug 是 `if (loading) return;`）；
/// * 用**真实**的 `eraseCache()` / `scanCacheFiles()` 跑一遍工具页的清除流程，
///   证明清完显示的是真实剩余量（受保护文件会被跳过，因此常常不是 0）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cache_file_inventory.dart';
import 'package:picakeep/foundation/cache_size_refresh.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/tools/io_tools.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  configureCoverLifecycleSqlite();

  group('并发闸门（方案 A：排队一次补跑）', () {
    test('扫描中到达的请求不被丢弃，最终一定跑第二轮', () async {
      var scans = 0;
      final firstScanStarted = Completer<void>();
      final releaseFirstScan = Completer<void>();
      final controller = CacheSizeRefreshController(scanner: () async {
        scans++;
        if (scans == 1) {
          firstScanStarted.complete();
          await releaseFirstScan.future;
          return const CacheSizeSnapshot(100, {'cover': 100});
        }
        return const CacheSizeSnapshot(0, {});
      });

      final first = controller.refresh();
      await firstScanStarted.future;
      expect(controller.isScanning, isTrue);

      // 第一次扫描还没结束就发第二次请求——旧实现在这里直接 return，请求被吞。
      final second = controller.refresh();
      var secondDone = false;
      unawaited(second.then((_) => secondDone = true));
      await Future<void>.delayed(Duration.zero);
      expect(secondDone, isFalse, reason: '第二次请求必须等补跑，不能在当前轮就被糊弄过去');

      releaseFirstScan.complete();
      await first;
      await second;

      expect(scans, 2, reason: '补跑必须真的发生，否则就是静默丢弃');
      expect(controller.value?.totalBytes, 0,
          reason: '补跑的结果才是最终值（这里是清完后的真实剩余）');
    });

    test('多次连点合并成一次补跑，不是排 N 次队', () async {
      var scans = 0;
      final release = Completer<void>();
      final started = Completer<void>();
      final controller = CacheSizeRefreshController(scanner: () async {
        scans++;
        if (scans == 1) {
          started.complete();
          await release.future;
        }
        return const CacheSizeSnapshot(1, {});
      });

      final first = controller.refresh();
      await started.future;
      final burst = [for (var i = 0; i < 5; i++) controller.refresh()];
      release.complete();
      await Future.wait([first, ...burst]);

      expect(scans, 2, reason: '5 次连点合并成 1 次补跑，共 2 轮扫描');
    });

    test('空闲时直接扫描，且所有等待者都会完成', () async {
      var scans = 0;
      final controller = CacheSizeRefreshController(scanner: () async {
        scans++;
        return CacheSizeSnapshot(scans, {'cover': scans});
      });
      await controller.refresh();
      expect(scans, 1);
      expect(controller.isScanning, isFalse);
      expect(controller.value?.totalBytes, 1);
      expect(controller.value?.purposeBytes, {'cover': 1});
    });

    test('扫描器抛异常也不能挂住调用方', () async {
      var scans = 0;
      final started = Completer<void>();
      final release = Completer<void>();
      final controller = CacheSizeRefreshController(scanner: () async {
        scans++;
        if (scans == 1) {
          started.complete();
          await release.future;
          throw StateError('扫描失败');
        }
        return const CacheSizeSnapshot(0, {});
      });

      final first = controller.refresh();
      await started.future;
      final queued = controller.refresh();
      release.complete();

      await expectLater(first, throwsStateError);
      // 排队的那次不能被异常连带挂死。
      await queued.timeout(const Duration(seconds: 5));
      expect(controller.isScanning, isFalse);
    });

    test('reset() 让结果作废，UI 据此退回"计算中"而不是画旧值', () {
      final controller = CacheSizeRefreshController(
        scanner: () async => const CacheSizeSnapshot(1, {}),
      );
      controller.reset();
      expect(controller.value, isNull);
    });
  });

  group('与真实 eraseCache/scanCacheFiles 联动（工具页清除流程）', () {
    late Directory workspace;

    setUpAll(() async {
      // 使用真实 App 路径：eraseCache()/scanCacheFiles() 都从 App.dataPath 与
      // App.cachePath 取根，只有替换掉它们才能观察到真实行为。
      // `App.init` 里的 dataPath/cachePath 是 late final，**一个进程只能初始化
      // 一次**，所以放在 setUpAll 而不是 setUp。
      SharedPreferences.setMockInitialValues({});
      workspace = await Directory.systemTemp.createTemp('pk011_clear_cache_');
      await App.init(
        dataPathOverride: p.join(workspace.path, 'data'),
        cachePathOverride: p.join(workspace.path, 'cache'),
      );
    });
    tearDownAll(() async {
      await closeCoverLifecycleFixture();
      if (await workspace.exists()) {
        await workspace.delete(recursive: true);
      }
    });

    Future<File> write(String relative, int size) async {
      final file = File(p.join(workspace.path, relative));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(List.filled(size, 1));
      await file.setLastModified(DateTime(2020, 1, 1));
      return file;
    }

    /// 工具页 `_scanCacheSnapshot` 的等价物（同一组根、同一次扫描取两个值）。
    Future<CacheSizeSnapshot> scan() async {
      final inventory = await scanCacheFiles([
        App.cachePath,
        '${App.dataPath}${Platform.pathSeparator}cache',
        '${App.dataPath}${Platform.pathSeparator}local_library_cache'
            '${Platform.pathSeparator}covers',
      ]);
      return CacheSizeSnapshot(inventory.totalBytes, inventory.purposeBytes);
    }

    test('清缓存后重算：总占用与七项小计同时更新，且互不矛盾', () async {
      await write('cache/remote_library_covers/cover.jpg', 194);
      await write('cache/image_pipeline/native_backing/source.rgba', 100);

      final controller = CacheSizeRefreshController(scanner: scan);
      await controller.refresh();
      expect(controller.value?.totalBytes, 294);
      expect(controller.value?.purposeBytes, {'cover': 194, 'workspace': 100});

      // 工具页 `_clearCache` 的真实顺序：eraseCache() → 重算（不是写 0）。
      await eraseCache();
      controller.reset();
      await controller.refresh();

      final snapshot = controller.value!;
      expect(snapshot.totalBytes, 0);
      expect(snapshot.purposeBytes, isEmpty,
          reason: '总占用归零时小计必须一起归零——两者来自同一次扫描');
    });

    test('清完仍有受保护文件时如实显示剩余量，不是 0', () async {
      final kept = await write('cache/remote_library_covers/kept.jpg', 64);
      await write('cache/remote_library_covers/gone.jpg', 64);

      // eraseCache() 会跳过 isCacheFileProtected() 命中的文件（数据安全边界）。
      final release = RemoteLibraryDataSource.protectCacheFile(kept.path);
      addTearDown(release);

      final controller = CacheSizeRefreshController(scanner: scan);
      await controller.refresh();
      expect(controller.value?.totalBytes, 128);

      await eraseCache();
      controller.reset();
      await controller.refresh();

      final snapshot = controller.value!;
      expect(await kept.exists(), isTrue, reason: '受保护文件必须被跳过');
      expect(snapshot.totalBytes, 64,
          reason: 'remaining>0 时硬写 0 就是乐观谎报，必须如实显示');
      expect(snapshot.purposeBytes['cover'], 64,
          reason: '小计与总占用口径一致，不能一个 0 一个 64');
    });

    test('改完上限立刻清缓存：清缓存登记为补跑，最终数字是清完之后的', () async {
      await write('cache/remote_library_covers/cover.jpg', 500);

      var scans = 0;
      final slowStarted = Completer<void>();
      final releaseSlow = Completer<void>();
      final controller = CacheSizeRefreshController(scanner: () async {
        scans++;
        final snapshot = await scan();
        if (scans == 1) {
          // 让第一轮（改上限触发的刷新）停在半路，模拟"还没跑完就点了清除"。
          slowStarted.complete();
          await releaseSlow.future;
        }
        return snapshot;
      });

      final afterLimitEdit = controller.refresh();
      await slowStarted.future;

      // 用户此刻点「清除缓存」：真实文件已被删掉，然后请求刷新。
      await eraseCache();
      controller.reset();
      final afterClear = controller.refresh();
      releaseSlow.complete();
      await Future.wait([afterLimitEdit, afterClear]);

      expect(scans, 2, reason: '清缓存的请求必须被登记为补跑，不能被闸门吞掉');
      expect(controller.value?.totalBytes, 0, reason: '最终显示必须来自清完之后的扫描');
      expect(controller.value?.purposeBytes, isEmpty);
    });
  });
}
