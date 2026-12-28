/// 080 P2：下载根与系统相册的隔离（`.nomedia` / 开关 / 批量 scanFile）。
///
/// 三条铁律（080 §4 P2）：
/// 1. `.nomedia` **只写源根或清理之后**，绝不"复制前写目标根"（M2 快照会判冲突）；
/// 2. 开关落 `SharedPreferences`（`download_root_media_visible`，默认 false），
///    **不复用 settings[177]、不新增索引**；
/// 3. 原生通道失败一律静默降级，不影响迁移。
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_media_visibility.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory workspace;
  final calls = <MethodCall>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    debugResetDownloadMediaVisibility();
    workspace = await Directory.systemTemp.createTemp('pk80_media_');
    calls.clear();
    messenger.setMockMethodCallHandler(kMigrationMediaChannel, (call) async {
      calls.add(call);
      if (call.method == 'scanFiles') {
        final args = call.arguments;
        if (args is Map && args['paths'] is List) {
          return (args['paths'] as List).length;
        }
        return 0;
      }
      if (call.method == 'forgetPaths') {
        return 1;
      }
      return 0;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(kMigrationMediaChannel, null);
    debugResetDownloadMediaVisibility();
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄，留在临时目录即可。
    }
  });

  Future<Directory> seedRoot(String name, {int images = 1}) async {
    final root = Directory(p.join(workspace.path, name));
    for (var i = 0; i < images; i++) {
      final file = File(p.join(root.path, 'work$i', '$i.jpg'));
      await file.create(recursive: true);
      await file.writeAsString('IMG');
    }
    return root;
  }

  File marker(String root) => File(p.join(root, kNoMediaFileName));

  /// 所有 `forgetPaths` 调用里出现过的根（展平）。
  Set<String> forgotRoots() => calls
      .where((call) => call.method == 'forgetPaths')
      .map((call) => ((call.arguments as Map)['paths'] as List).cast<String>())
      .expand((paths) => paths)
      .toSet();

  test('默认关闭：load 读到 false，applyRoot 写出 .nomedia', () async {
    final root = await seedRoot('download');
    final visibility = DownloadMediaVisibility.instance;

    await visibility.load();
    expect(visibility.visible, isFalse);
    expect(visibility.loaded, isTrue);

    expect(await visibility.applyRoot(root.path), isTrue);
    expect(marker(root.path).existsSync(), isTrue);
    // 088 收官修复（阻断回归）：**不能**再删这个根的索引行。
    //
    // 旧实现写完 `.nomedia` 就 `forgetRoot(root)`，而 `applyRoot` 会在迁移
    // **开始前**对目标根调用 —— 那时目标根里正是刚 seed 的 `download.db`。
    // 删 MediaStore 行在共享存储上可能连文件一起删，真机事故就是这么丢的库。
    expect(calls.where((call) => call.method == 'forgetPaths'), isEmpty,
        reason: '写标记 ≠ 删索引：删索引可能删掉真实文件');
    expect(calls.where((call) => call.method == 'scanFiles'), isEmpty,
        reason: '不可见时不该通知 MediaStore 新增索引');
  });

  test('hideRoot 不清索引：根里已有内容时一个 forgetPaths 都不发', () async {
    final root = await seedRoot('download', images: 2);
    final visibility = DownloadMediaVisibility.instance;

    expect(await visibility.hideRoot(root.path), isTrue);

    expect(marker(root.path).existsSync(), isTrue);
    expect(calls, isEmpty, reason: 'hideRoot 只允许写 .nomedia，不碰 MediaStore');
    expect(File(p.join(root.path, 'work0', '0.jpg')).existsSync(), isTrue);
  });

  test('showRoot：目录不存在返回 false（没有"可显示"的根）', () async {
    final missing = p.join(workspace.path, 'missing');
    expect(await DownloadMediaVisibility.instance.showRoot(missing), isFalse);
    expect(calls, isEmpty);
  });

  test('目录不存在：hideRoot 返回 false 且不抛', () async {
    final missing = p.join(workspace.path, 'not_here');
    expect(await DownloadMediaVisibility.instance.hideRoot(missing), isFalse);
    expect(await Directory(missing).exists(), isFalse);
  });

  test('setVisible(true)：落盘 + 删除 .nomedia + 批量 scanFiles', () async {
    final root = await seedRoot('download', images: 2);
    final visibility = DownloadMediaVisibility.instance;
    await visibility.load();
    await visibility.applyRoot(root.path);
    expect(marker(root.path).existsSync(), isTrue);

    await visibility.setVisible(true, roots: <String>[root.path]);

    expect(visibility.visible, isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(kDownloadRootMediaVisiblePrefsKey), isTrue);
    expect(marker(root.path).existsSync(), isFalse);

    final scan = calls.where((call) => call.method == 'scanFiles').toList();
    expect(scan, hasLength(1), reason: '开启时必须主动通知 MediaStore');
    final args = scan.single.arguments as Map;
    final paths = (args['paths'] as List).cast<String>();
    expect(paths, hasLength(2));
    expect(paths.every((path) => path.endsWith('.jpg')), isTrue);
  });

  test('setVisible(false)：落盘 + 写回 .nomedia', () async {
    final root = await seedRoot('download');
    final visibility = DownloadMediaVisibility.instance;
    await visibility.setVisible(true, roots: <String>[root.path]);
    expect(marker(root.path).existsSync(), isFalse);

    await visibility.setVisible(false, roots: <String>[root.path]);

    expect(visibility.visible, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(kDownloadRootMediaVisiblePrefsKey), isFalse);
    expect(marker(root.path).existsSync(), isTrue);
  });

  test('原生通道失败：scanPaths 返回 0，不抛（静默降级）', () async {
    messenger.setMockMethodCallHandler(kMigrationMediaChannel, (call) async {
      throw PlatformException(code: 'unavailable');
    });

    final scanned = await DownloadMediaVisibility.instance
        .scanPaths(<String>[p.join(workspace.path, 'a.jpg')]);
    expect(scanned, 0);
  });

  test('forgetRoot：不再要求目录消失，迁移完成即通知（must-fix 3）', () async {
    final root = await seedRoot('old');
    final visibility = DownloadMediaVisibility.instance;

    // 目录还在也必须通知：迁移只删源**条目**，源根目录本身永远保留。
    expect(await visibility.forgetRoot(root.path), 1);
    final forget = calls.where((call) => call.method == 'forgetPaths').toList();
    expect(forget, hasLength(1));
    expect((forget.single.arguments as Map)['paths'], <String>[root.path]);
  });

  group('迁移接线（DownloadMigrationController）', () {
    setUp(() async {
      final controller = DownloadMigrationController.instance;
      await controller.setLowStorageMode(false);
    });

    test('默认：复制前写目标根标记、迁移后仍在，只清理旧根的索引行', () async {
      final from = await seedRoot('old');
      final to = p.join(workspace.path, 'new');
      expect(Directory(to).existsSync(), isFalse, reason: '迁移前目标根不存在');
      expect(marker(to).existsSync(), isFalse, reason: '迁移前目标根没有标记');

      final result = await DownloadMigrationController.instance
          .start(from: from.path, to: to);

      expect(result, isNotNull);
      expect(result!.movedEntries, 1);
      expect(File(p.join(to, 'work0', '0.jpg')).existsSync(), isTrue);
      expect(marker(to).existsSync(), isTrue, reason: '默认下载根必须对相册不可见');
      expect(calls.where((call) => call.method == 'scanFiles'), isEmpty);
      // 088 收官修复：只通知 MediaStore 忘掉**旧根**的残留行。
      // 目标根（写标记后）绝不能再出现在 forgetPaths 里 —— 那条路径会在迁移
      // 开始前对着刚 seed 的 `to/download.db` 删行，共享存储上可能连文件一起删。
      final forgot = forgotRoots();
      expect(forgot, isNot(contains(to)), reason: '目标是正在建的根，不能删它的索引');
      expect(forgot, contains(from.path));
      // 三态判定不受 .nomedia 影响：旧根条目清完 → empty。
      expect(await downloadEntriesState(from.path, to: to),
          DownloadEntriesState.empty);
    });

    test('时序：runner 开始复制的那一刻，目标根已经有 .nomedia（must-fix 2）',
        () async {
      final from = await seedRoot('old');
      final to = Directory(p.join(workspace.path, 'new'))
        ..createSync(recursive: true);
      var markerAtCopyStart = false;
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) {
        markerAtCopyStart = marker(to).existsSync();
        return migrateDownloadEntries(
          from: from,
          to: to,
          deleteSourceAsWeGo: deleteSourceAsWeGo,
          onProgress: onProgress,
          shouldStop: shouldStop,
          retryEntries: retryEntries,
          cleanupEntries: cleanupEntries,
        );
      };
      addTearDown(() => debugDownloadMigrationRunner = null);

      await DownloadMigrationController.instance
          .start(from: from.path, to: to.path);

      expect(markerAtCopyStart, isTrue,
          reason: '标记必须在复制开始**之前**写好，否则复制期间目标根已被索引');
    });

    // 080 最后复查（阻断）：源根没清干净时删 MediaStore 行 = 相册丢图
    // （文件还在、索引没了）。失败/停止/unknown 都必须跳过 forgetRoot(from)。
    test('失败：不删旧根索引（阻断回归）', () async {
      final from = await seedRoot('old');
      final to = Directory(p.join(workspace.path, 'new'))
        ..createSync(recursive: true);
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async =>
          const DownloadMigrationResult(
            movedEntries: 0,
            skippedEntries: 0,
            failures: <String>['work0: 测试注入失败'],
            stopped: false,
            failedNames: <String>['work0'],
          );
      addTearDown(() => debugDownloadMigrationRunner = null);

      await DownloadMigrationController.instance
          .start(from: from.path, to: to.path);

      expect(forgotRoots(), isNot(contains(from.path)),
          reason: '源根还有文件时删索引 = 相册丢图');
      expect(File(p.join(from.path, 'work0', '0.jpg')).existsSync(), isTrue);
    });

    test('停止：不删旧根索引', () async {
      final from = await seedRoot('old');
      final to = Directory(p.join(workspace.path, 'new'))
        ..createSync(recursive: true);
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async =>
          const DownloadMigrationResult(
            movedEntries: 0,
            skippedEntries: 0,
            failures: <String>[],
            stopped: true,
          );
      addTearDown(() => debugDownloadMigrationRunner = null);

      await DownloadMigrationController.instance
          .start(from: from.path, to: to.path);

      expect(forgotRoots(), isNot(contains(from.path)),
          reason: '用户点停止后源根仍是完整的一份，不能把它的相册索引删掉');
    });

    test('源状态 unknown：不删旧根索引', () async {
      // 父目录也不存在 → downloadEntriesState 返回 unknown（SD 卡拔出/挂载点消失）。
      final from = p.join(workspace.path, 'missing_parent', 'old');
      final to = Directory(p.join(workspace.path, 'new'))
        ..createSync(recursive: true);
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async =>
          const DownloadMigrationResult(
            movedEntries: 0,
            skippedEntries: 0,
            failures: <String>[],
            stopped: false,
          );
      addTearDown(() => debugDownloadMigrationRunner = null);

      await DownloadMigrationController.instance
          .start(from: from, to: to.path);

      expect(await downloadEntriesState(from), DownloadEntriesState.unknown);
      expect(forgotRoots(), isNot(contains(from)),
          reason: '读不到源根时不能假设它空了');
    });

    test('开关开：迁移后新根没有 .nomedia，并通知 MediaStore', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kDownloadRootMediaVisiblePrefsKey: true,
      });
      debugResetDownloadMediaVisibility();
      final from = await seedRoot('old');
      final to = p.join(workspace.path, 'new');

      await DownloadMigrationController.instance
          .start(from: from.path, to: to);

      expect(marker(to).existsSync(), isFalse);
      final scan = calls.where((call) => call.method == 'scanFiles').toList();
      expect(scan, hasLength(1));
      expect((scan.single.arguments as Map)['paths'], isNotEmpty);
    });
  });

  group('日志里的根标签（088 收官修复）', () {
    test('返回最后两段：同名不同父可区分，又不泄露完整路径', () {
      expect(downloadRootLogLabel('/storage/emulated/0/1/pica/picakeep/p'),
          'picakeep/p');
      expect(downloadRootLogLabel('/storage/emulated/0/1/pica/p'), 'pica/p');
      expect(downloadRootLogLabel('/tmp/_migtest/p'), '_migtest/p');
      expect(downloadRootLogLabel('/tmp/p'), 'tmp/p');
      // 同名不同父的两个根必须给出不同标签，这正是事故日志判不出的原因。
      expect(downloadRootLogLabel('/a/_migtest/p'),
          isNot(downloadRootLogLabel('/a/test/p')));
    });

    test('尾部斜杠 / 单段 / 空 / 根目录的占位符不变', () {
      expect(downloadRootLogLabel('/a/b/'), 'a/b');
      expect(downloadRootLogLabel('b'), 'b');
      expect(downloadRootLogLabel('   '), '<empty>');
      expect(downloadRootLogLabel('/'), '<root>');
    });
  });
}
