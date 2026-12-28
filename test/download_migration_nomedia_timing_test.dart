/// 「复制到本应用」的 `.nomedia` **时机**：必须是复制**前**，不是复制**后**。
///
/// ## 这不是性能测试
///
/// `.nomedia` 是 MediaScanner 的整棵子树跳过标记（见
/// `download_directory_migration.dart:21-30`）。旧实现把它写在
/// `copyDirectoryContents` **返回之后**（`download_migration_controller.dart:602`）：
/// 复制期间目标根是空的、标记还不存在，MediaProvider 从第一个文件落地起就在扫 ——
/// 用户实测迁移后「相册」持续 96.8% CPU 约 90 秒。
///
/// ## 三条用例各自钉住什么
///
/// 1. **中间态**：取样的时刻必须是「第一个文件已经复制完、但任务还在跑」，
///    并且当场断言 `isRunning == true` / `phase == copying` —— 否则在终态取样
///    会因为"复制后本来就会补写标记"而假绿；
/// 2. **全部失败**：旧实现在复制全挂时照样写 `.nomedia` ⇒ 目标只剩一个标记、
///    内容为空，用户看到的是"已完成"的假象。失败必须把标记撤掉；
/// 3. **被停止 / 中途抛异常**：同样不能把"复制前写下的标记"当作完成状态留下。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_media_visibility.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  final controller = DownloadMigrationController.instance;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    // 单例：`visible` 会跨用例泄漏（true 会让 applyRoot 删标记而不是写）。
    debugResetDownloadMediaVisibility();
    debugMigrationEntryFails = null;
    debugMigrationSpaceProbe = null;
    workspace = await Directory.systemTemp.createTemp('picakeep_nomedia_timing_');
  });

  tearDown(() async {
    debugMigrationEntryFails = null;
    debugMigrationSpaceProbe = null;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄；留在临时目录即可。
    }
  });

  /// 目录下所有文件（相对路径，已排序）；目录不存在 ⇒ 空。
  List<String> filesUnder(String path) {
    final directory = Directory(path);
    if (!directory.existsSync()) {
      return const <String>[];
    }
    return directory
        .listSync(recursive: true, followLinks: false)
        .whereType<File>()
        .map((file) => p.relative(file.path, from: path).replaceAll('\\', '/'))
        .toList()
      ..sort();
  }

  Future<void> writeFile(String path, int bytes) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(bytes, 0x41));
  }

  /// 在**复制中间态**取样：只记录 `phase == copying && completed > 0` 的帧。
  ///
  /// `completed` 是"已复制完的文件数"，`> 0` 表示至少一个文件已经落地 ——
  /// 这正是旧实现"裸奔"的窗口。
  List<String> sampleDuringCopy(String to) {
    final samples = <String>[];
    void listener() {
      final progress = controller.progress;
      if (!controller.isRunning) return;
      if (progress == null ||
          progress.phase != DownloadMigrationPhase.copying ||
          progress.completed <= 0) {
        return;
      }
      samples.add('running=${controller.isRunning} '
          'phase=${progress.phase.name} completed=${progress.completed} '
          'marker=${File(p.join(to, kNoMediaFileName)).existsSync()} '
          'files=${filesUnder(to).join(',')}');
    }

    controller.addListener(listener);
    addTearDown(() => controller.removeListener(listener));
    return samples;
  }

  group('复制期间目标根必须已被 .nomedia 隔离', () {
    test('第一个文件复制完成时目标根已有 .nomedia（中间态取样）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'comicA', '001.jpg'), 64);
      await writeFile(p.join(from.path, 'comicB', '001.jpg'), 64);
      final to = p.join(workspace.path, 'to');

      final samples = sampleDuringCopy(to);
      final result = await controller.startCopy(from: from.path, to: to);

      expect(result, isNotNull);
      expect(result!.failures, isEmpty);
      expect(samples, isNotEmpty, reason: '必须在复制中间态取到样，不能在终态取样');
      expect(samples.first, contains('running=true'));
      expect(samples.first, contains('phase=copying'));
      expect(samples.first, contains('marker=true'),
          reason: '复制期间目标根裸奔（.nomedia 写晚了）：${samples.first}');
      // 终态同样保留标记（不变量 1）。
      expect(File(p.join(to, kNoMediaFileName)).existsSync(), isTrue);
    });

    test('复制全部失败 ⇒ 不残留 .nomedia（不留"只有标记、内容为空"的假完成）',
        () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'comic', '001.jpg'), 64);
      debugMigrationEntryFails = (name) => name == 'comic';
      final to = p.join(workspace.path, 'to');

      final result = await controller.startCopy(from: from.path, to: to);

      expect(result, isNotNull);
      expect(result!.failures, isNotEmpty, reason: '这条用例的前提是复制全挂');
      expect(File(p.join(to, kNoMediaFileName)).existsSync(), isFalse,
          reason: '复制没完成却留下标记 = 假完成（旧实现的既有缺陷）');
      expect(filesUnder(to), isEmpty);
    });

    test('被停止 ⇒ 撤掉复制前写入的 .nomedia', () async {
      // Exercise the entry-boundary marker rollback deterministically. A tiny
      // production background copy may finish both files before its coalesced
      // completion snapshot reaches the controller; that is not cancellation.
      debugMigrationConcurrencyOverride = 1;
      addTearDown(() => debugMigrationConcurrencyOverride = 0);
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'comicA', '001.jpg'), 64);
      await writeFile(p.join(from.path, 'comicB', '001.jpg'), 64);
      final to = p.join(workspace.path, 'to');

      final samples = sampleDuringCopy(to);
      // 第一个文件一落地就请求停止：第二个条目会被 shouldStop 挡在门外。
      void stopAfterFirst() {
        final progress = controller.progress;
        if (controller.isRunning &&
            progress?.phase == DownloadMigrationPhase.copying &&
            (progress?.completed ?? 0) > 0) {
          controller.requestStop();
        }
      }

      controller.addListener(stopAfterFirst);
      addTearDown(() => controller.removeListener(stopAfterFirst));

      final result = await controller.startCopy(from: from.path, to: to);

      expect(result, isNotNull);
      expect(result!.stopped, isTrue);
      expect(samples, isNotEmpty);
      expect(File(p.join(to, kNoMediaFileName)).existsSync(), isFalse,
          reason: '停止不是完成：不能留下半成品标记');
    });

    test('复制中途抛异常 ⇒ 撤掉标记（标记先写、异常后回滚）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'comicA', '001.jpg'), 64);
      await writeFile(p.join(from.path, 'comicB', '001.jpg'), 64);
      final to = p.join(workspace.path, 'to');

      final samples = sampleDuringCopy(to);
      // 让第二个条目在复制途中"源消失"：条目级异常会被吞掉，随后统计文件数
      // 那一步读不到目录，异常从 copyDirectoryContents 冒出来。
      var vanished = false;
      debugMigrationEntryFails = (name) {
        if (name == 'comicB' && !vanished) {
          vanished = true;
          Directory(p.join(from.path, name)).deleteSync(recursive: true);
          return true;
        }
        return false;
      };

      await expectLater(
        controller.startCopy(from: from.path, to: to),
        throwsA(anything),
      );

      expect(samples, isNotEmpty,
          reason: '中间态必须已经写过标记，否则回滚用例证明不了什么：$samples');
      expect(samples.first, contains('marker=true'));
      expect(File(p.join(to, kNoMediaFileName)).existsSync(), isFalse,
          reason: '抛异常后不能把复制期的标记留在目标根');
    });

    test('重复复制不重复写：已有标记不被重写', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'comic', '001.jpg'), 64);
      final to = p.join(workspace.path, 'to');

      final first = await controller.startCopy(from: from.path, to: to);
      expect(first, isNotNull);
      final marker = File(p.join(to, kNoMediaFileName));
      expect(marker.existsSync(), isTrue);
      // 把 mtime 拨回 2000 年：第二次如果重写，时间会被刷新。
      marker.setLastModifiedSync(DateTime(2000));

      final second = await controller.startCopy(from: from.path, to: to);
      expect(second, isNotNull);
      expect(second!.failures, isEmpty);
      expect(marker.lastModifiedSync().year, 2000,
          reason: '标记已存在时 hideRoot 不该再写一遍');
    });

    // 前置约束：标记不能写到空间闸门之前。
    //
    // 本仓的 MF-1 要求「空间不足被拒绝时目标里零新建内容」（连目录都不建，
    // 见 `download_migration_copy_space_and_retention_test.dart` 的 MF-4 组）。
    // 所以 `startCopy` 不能把 `ensureRoot`/`hideRoot` 提到
    // `copyDirectoryContents` 调用之前 —— 闸门在它内部。这条用例钉住这一点。
    test('空间闸门拒绝 ⇒ 目标里连目录都不建（标记不能在闸门之前写）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'comic', 'big.bin'), 10 * 1024 * 1024);
      debugMigrationSpaceProbe = (_) async => 5 * 1024 * 1024;
      final to = p.join(workspace.path, 'to');

      await expectLater(
        controller.startCopy(from: from.path, to: to),
        throwsA(isA<DownloadMigrationException>()),
      );

      expect(Directory(to).existsSync(), isFalse,
          reason: '拒绝时目标目录都不该被建出来（标记更不能有）');
    });
  });
}
