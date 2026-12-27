/// 迁移任务壳的启动注册（composition root，077 P0）。
///
/// 为什么单独一个文件：
/// - `migration_task.dart` 被 M1/M2/M3 三个链路 import；若它反向 import 三个
///   链路，会形成 `migration_task ↔ pixiv_*` 环，且壳会依赖具体链路；
/// - `pixiv_library.dart` 若 import `pixiv_download_root.dart` 会形成
///   `pixiv_download_root → pixiv_library_locations → pixiv_library →
///   pixiv_download_root` 环。
///
/// 这里作为唯一 composition root，只在 `main.dart` 引用；注册本身只读，
/// 不创建目录/数据库。
library;

import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/migration_metadata_reader.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/pixiv_download_root.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart'
    show kPixivLibraryMergeTaskKind;

/// 注册 M1/M2/M3 的 Checkpoint（幂等：`registerCheckpoint` 按 kind 覆盖）。
///
/// **必须在 `appdata.readEssentialData()` 之后调用**：
/// `effectivePixivDownloadRoot()` 依赖 `settings[pixivDownloadDirSettingIndex]`/`settings[22]`。
void registerMigrationCheckpoints() {
  final controller = MigrationTaskController.instance;
  controller
    ..registerCheckpoint(const PixivLegacyMigrationCheckpoint())
    ..registerCheckpoint(PixivRootMoveCheckpoint(
      applySettings: (to) async {
        appdata.settings[pixivDownloadDirSettingIndex] = to;
        await appdata.updateSettings();
      },
    ))
    ..registerCheckpoint(const _LivePixivBatchCheckpoint())
    // 启动安装已注册同一个实现；这里幂等重注册，保证只读设置后入口仍在。
    ..registerCheckpoint(const PixivLibraryMergeCheckpoint());
}

/// Pixiv 库合并的 checkpoint：`hasPending` 只读 journal 文件状态（包括损坏/
/// 不支持版本，均不自动修复）；`resume` 只调用 gate 里由 D 注册的显式恢复
/// 处理器，未注册时抛出明确错误，绝不静默成功，也绝不自动开始恢复。
class PixivLibraryMergeCheckpoint implements MigrationCheckpoint {
  const PixivLibraryMergeCheckpoint();

  @override
  String get kind => kPixivLibraryMergeTaskKind;

  @override
  Future<bool> hasPending() async =>
      PixivLibraryMergeGate.instance.hasBlockingJournal;

  @override
  Future<void> resume() async {
    final handler = PixivLibraryMergeGate.registeredResumeHandler;
    if (handler == null) {
      throw StateError(
        'Pixiv 库合并恢复处理器尚未注册，无法继续未完成的合并（未执行任何写入或删除）',
      );
    }
    await handler();
  }
}

/// M3 的 live checkpoint：**每次现取** `PixivLibrary`，不缓存根。
///
/// 不能注册 `PixivBatchCheckpoint(PixivLibrary(effectivePixivDownloadRoot()))`：
/// 用户改 `settings[pixivDownloadDirSettingIndex]` 后旧 library 会指向旧根，`hasPending` 永远 false。
class _LivePixivBatchCheckpoint implements MigrationCheckpoint {
  const _LivePixivBatchCheckpoint();

  PixivLibrary _library() => PixivLibrary(effectivePixivDownloadRoot());

  @override
  String get kind => kPixivBatchMigrationTaskKind;

  @override
  Future<bool> hasPending() {
    final root = effectivePixivDownloadRoot();
    return readMigrationMetadata(
      'pixiv-batch-pending:$root',
      () => PixivLibrary(root).pending().isNotEmpty,
    );
  }

  @override
  Future<void> resume() async {
    final controller = MigrationTaskController.instance;
    if (controller.isRunning &&
        controller.current?.kind != kPixivBatchMigrationTaskKind) {
      throw StateError('有其它迁移任务正在运行，请稍后重试');
    }
    final library = _library();
    final rows = library.pending();
    if (rows.isEmpty) {
      if (controller.current?.kind == kPixivBatchMigrationTaskKind) {
        controller.current!.finish();
      }
      return;
    }
    // 一个 resume 只 begin 一次、只 finish 一次：多行 pending 不能逐条 begin。
    final handle = controller.current?.kind == kPixivBatchMigrationTaskKind
        ? controller.current!
        : controller.begin(
            kind: kPixivBatchMigrationTaskKind,
            source: library.root,
            total: rows.length,
          );
    try {
      var bytesBase = 0;
      for (var i = 0; i < rows.length; i++) {
        final rowBase = bytesBase;
        await library.resume(
          rows[i]['id'] as String,
          handle: handle,
          rowIndex: i.toDouble(),
          rowCount: rows.length,
          bytesBase: rowBase,
          onBytes: (p, t, file, fp, ft) {
            // 外层按行累计；p 是本行内累计字节，不能直接当任务累计。
            bytesBase = rowBase + p;
          },
        );
        handle.report(
          stage: 'resuming',
          completed: i + 1,
          total: rows.length,
          processedBytes: bytesBase,
          totalBytes: 0, // M3 不预扫批次总量
          overallFraction: (i + 1) / rows.length,
        );
      }
      handle.finish();
    } catch (e) {
      handle.fail(e);
      rethrow;
    }
  }
}
