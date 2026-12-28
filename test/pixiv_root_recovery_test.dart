import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_directory_migration.dart'
    show kNoMediaFileName;
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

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
  final provider = PathProviderPlatform.instance;
  late Directory workspace;
  late PixivLibrary library;
  late PixivFolder folder;
  late String target;
  var fixture = 0;

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('pk47_root_recovery_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
  });
  setUp(() async {
    for (final name in [
      'pixiv_root_move.json',
      'pixiv_library_locations.json'
    ]) {
      final file = File(p.join(App.dataPath, name));
      if (file.existsSync()) await file.delete();
    }
    library = PixivLibrary(p.join(workspace.path, 'source_${fixture++}'));
    target = p.join(workspace.path, 'target_$fixture');
    await library.initialize();
    folder = await library.createFolder('壁纸');
    await File(p.join(folder.path, 'work.png')).writeAsString('complete bytes');
    final db = PixivLibrary.openDownloads(folder.path);
    try {
      db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)',
          ['pixiv1', '作品', '作者', 1, 'work.png', 1, '{}']);
    } finally {
      db.dispose();
    }
  });
  tearDownAll(() async {
    PixivLibraryMergeGate.installTestAllowGuard();
    expect(PixivLibrary.rootWriteBlocked, isNotNull);
    await closeCoverLifecycleFixture();
    LocalTrashStore.instance.dispose();
    PathProviderPlatform.instance = provider;
    await workspace.delete(recursive: true);
  });

  for (final stage in [
    'preparing',
    'copy',
    'published',
    'cleaning',
    'cleaned',
    'rebased'
  ]) {
    test(
        'root relocation resumes after $stage without losing identity or files',
        () async {
      await expectLater(
          relocatePixivLibrary(library.root, target, afterStage: (value) {
            if (value == stage) throw StateError('interrupted');
          }),
          throwsStateError);
      expect(hasPendingPixivRootMove, isTrue);
      final existingDatabases = [library.dbPath, p.join(target, 'download.db')]
          .where((path) => File(path).existsSync());
      final beforeMaintenance = {
        for (final path in existingDatabases)
          path: File(path).readAsBytesSync(),
      };
      expect((await library.maintain()).deferredReason, 'root-migration');
      expect((await PixivLibrary(target).maintain()).deferredReason,
          'root-migration');
      for (final entry in beforeMaintenance.entries) {
        expect(File(entry.key).readAsBytesSync(), entry.value);
      }
      await resumePixivRootMove();
      final moved = PixivLibrary(target).folder(folder.id);
      expect(moved.libraryId, folder.libraryId);
      expect(File(p.join(moved.path, 'work.png')).readAsStringSync(),
          'complete bytes');
      expect(Directory(library.root).existsSync(), isFalse);
      expect(hasPendingPixivRootMove, isFalse);
      expect(resolvePixivLibraryRoot(library.root), target);
    });
  }

  test('damaged target on cleanup resume preserves the complete source',
      () async {
    await expectLater(
        relocatePixivLibrary(library.root, target, afterStage: (stage) {
          if (stage == 'cleaning') throw StateError('interrupted');
        }),
        throwsStateError);
    final damaged = File(p.join(target, folder.relativePath, 'work.png'));
    await damaged.writeAsString('partial');
    await expectLater(resumePixivRootMove(), throwsStateError);
    expect(File(p.join(folder.path, 'work.png')).readAsStringSync(),
        'complete bytes');
    expect(File(library.dbPath).existsSync(), isTrue);
    expect(hasPendingPixivRootMove, isTrue);
    await damaged.writeAsString('complete bytes');
    await resumePixivRootMove();
    expect(hasPendingPixivRootMove, isFalse);
  });

  test('migration blocks mutations and download leases on both roots',
      () async {
    await expectLater(
        relocatePixivLibrary(library.root, target, afterStage: (stage) {
          if (stage == 'preparing') throw StateError('interrupted');
        }),
        throwsStateError);
    await expectLater(library.createFolder('New'), throwsStateError);
    await expectLater(library.setDefault(folder.id), throwsStateError);
    await expectLater(library.reorder([folder.id, 'root']), throwsStateError);
    await expectLater(PixivLibrary(target).initialize(), throwsStateError);
    expect(() => library.acquireLease(folder.id), throwsStateError);
    expect(() => PixivLibrary(target).acquireLease('root'), throwsStateError);
    // Browsing and unrelated libraries remain available.
    expect(library.folders().length, 2);
    await PixivLibrary(p.join(workspace.path, 'unrelated')).initialize();
    await resumePixivRootMove();
    final lease = PixivLibrary(target).acquireLease(folder.id);
    PixivLibrary.releaseLease(lease);
  });

  test(
      'recovery after journal rebasing does not revalidate against old DB bytes',
      () async {
    await library.rename(folder.id, '新名字');
    // Completed rename receipts no longer retain paths; a transfer receipt
    // still carries sourceRoot, so rebasing must continue to update DB bytes.
    await library.transfer(library.find(folder.id, 'pixiv1')!, 'root',
        move: false);
    final before = await PixivLibrary.snapshotOf(library.root);
    await expectLater(
        relocatePixivLibrary(library.root, target, afterStage: (stage) {
          if (stage == 'rebased') throw StateError('interrupted');
        }),
        throwsStateError);
    expect(await PixivLibrary.matchesSnapshot(target, before), isFalse,
        reason: 'transfer receipt sourceRoot was rebased inside download.db');
    await resumePixivRootMove();
    expect(PixivLibrary(target).folder(folder.id).name, '新名字');
    expect(hasPendingPixivRootMove, isFalse);
  });

  test('invalid saved stage fails without removing the source', () async {
    await expectLater(
        relocatePixivLibrary(library.root, target, afterStage: (stage) {
          if (stage == 'copy') throw StateError('interrupted');
        }),
        throwsStateError);
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    final data = jsonDecode(journal.readAsStringSync()) as Map;
    data['stage'] = 'unknown';
    journal.writeAsStringSync(jsonEncode(data));
    await expectLater(resumePixivRootMove(), throwsStateError);
    expect(File(p.join(folder.path, 'work.png')).readAsStringSync(),
        'complete bytes');
  });
  test(
      'new source content while interrupted stops cleanup before removing originals',
      () async {
    await expectLater(
        relocatePixivLibrary(library.root, target, afterStage: (stage) {
          if (stage == 'cleaning') throw StateError('interrupted');
        }),
        throwsStateError);
    final added = File(p.join(library.root, 'new_note.txt'));
    await added.writeAsString('not copied');
    await expectLater(resumePixivRootMove(), throwsStateError);
    expect(added.readAsStringSync(), 'not copied');
    expect(File(library.dbPath).existsSync(), isTrue);
    expect(File(p.join(folder.path, 'work.png')).existsSync(), isTrue);
  });
  test('root relocation preserves empty directories too', () async {
    await Directory(p.join(library.root, 'empty', 'nested'))
        .create(recursive: true);
    await relocatePixivLibrary(library.root, target);
    expect(Directory(p.join(target, 'empty', 'nested')).existsSync(), isTrue);
  });

  // 080 P2 / 复查 must-fix 1：M2 的 `.nomedia` 只能写在 `cleaned` 段
  // （roots/redirects 写完之后）。写更早会被 `copy` 段的 `matchesSnapshot`
  // 判成"迁移目标内容冲突"，写更晚 journal 已经删了。
  test('080 P2：M2 迁移完成后目标根有 .nomedia，源根没有', () async {
    expect(File(p.join(library.root, kNoMediaFileName)).existsSync(), isFalse,
        reason: '源根不该被写标记（会改变快照与条目数）');
    await relocatePixivLibrary(library.root, target);
    expect(File(p.join(target, kNoMediaFileName)).existsSync(), isTrue,
        reason: '迁移完成后新下载根必须对系统相册不可见');
    expect(File(p.join(library.root, kNoMediaFileName)).existsSync(), isFalse);
  });

  // 074 §4 P1-1：M2 的全量读遍数从 8 降到 4。
  //
  // 口径（074 §7）：`snapshotOf` 调用次数 + `removeSnapshot` 调用次数。
  // 保留的 4 个点：`:211`（快照）、`:216`（copy 段"目标已完整→跳过复制"）、
  // `:250`（cleaning 段删源前目标复核）、`removeSnapshot`。
  test('074 P1：M2 整库搬迁的全量读从 8 遍降到 4 遍', () async {
    PixivLibrary.debugResetCounters();
    await relocatePixivLibrary(library.root, target);
    expect(PixivLibrary.debugFullReadPasses, 4,
        reason: '改动前是 8 遍（快照 + copy 预检 + copySnapshot 内源校验 + staging 确认 '
            '+ published 段源/目标各 1 + cleaning 段 + removeSnapshot）');
    expect(PixivLibrary.debugSnapshotCalls, 3);
    expect(PixivLibrary.debugRemoveSnapshotCalls, 1);
  });

  // 074 §4 P2：M2 只是**接入验证** —— 六阶段能映射成统一 MigrationProgress，
  // 不改 066 已接入的 `PixivRootMoveDialog` UI。
  test('074 P2：M2 六阶段映射成 MigrationProgress（stages 单位）', () async {
    final controller = MigrationTaskController.instance;
    final stages = <String>[];
    final units = <MigrationUnit>{};
    void listener() {
      final progress = controller.progress;
      if (progress == null) return;
      stages.add(progress.stage);
      units.add(progress.unit);
    }

    controller.addListener(listener);
    addTearDown(() => controller.removeListener(listener));

    await relocatePixivLibrary(library.root, target);

    expect(
      stages,
      containsAllInOrder(<String>[
        'preparing',
        'copy',
        'published',
        'cleaning',
        'cleaned',
        'rebased',
      ]),
      reason: '六个阶段必须各上报一次（M2 的 stage 是它自己的字符串）',
    );
    expect(units, contains(MigrationUnit.stages));
    expect(units, contains(MigrationUnit.bytes),
        reason: '077：copy 段已升级为字节级进度（stages 仍保留给其它阶段）');
    expect(controller.isRunning, isFalse);
  });

  test('legacy completion and trash migrate, compact and restore together',
      () async {
    await library.removeFolder(folder.id, keepWorks: false, useTrash: true);
    final trashId = library.trashedFolders().single['id'] as String;
    final db = PixivLibrary.openDownloads(library.root);
    try {
      db.execute('INSERT INTO pixiv_operations VALUES(?,?,?,?,NULL)', [
        'legacy-rename',
        'rename',
        jsonEncode({
          'folderId': folder.id,
          'name': folder.name,
          'from': p.join(library.root, 'old'),
          'to': folder.path,
        }),
        'complete',
      ]);
    } finally {
      db.dispose();
    }
    await relocatePixivLibrary(library.root, target);
    final relocated = PixivLibrary(target);
    await relocated.initialize();
    expect(relocated.trashedFolders().single['id'], trashId);
    final updated = PixivLibrary.openDownloads(target);
    try {
      final payload = jsonDecode(updated
          .select(
              "SELECT payload FROM pixiv_operations WHERE id='legacy-rename'")
          .single['payload'] as String) as Map;
      expect(payload['summaryVersion'], 1);
      expect(payload.containsKey('from'), isFalse);
    } finally {
      updated.dispose();
    }
    await relocated.restoreFolder(trashId);
    expect(relocated.folder(folder.id).libraryId, folder.libraryId);
    expect(File(relocated.find(folder.id, 'pixiv1')!.path).readAsStringSync(),
        'complete bytes');
  });

  // 078 §P0-4：`roots`/`redirects` 从 `published` 后移到 `cleaned`。
  group('078 P0-4：旧根保留到 cleaned 才销账', () {
    List<String> rootsFile() {
      final file = File(p.join(App.dataPath, 'pixiv_library_locations.json'));
      if (!file.existsSync()) return const <String>[];
      final data = jsonDecode(file.readAsStringSync()) as Map;
      return List<String>.from((data['roots'] as List?) ?? const <String>[]);
    }

    Map<String, dynamic> redirectsFile() {
      final file = File(p.join(App.dataPath, 'pixiv_library_locations.json'));
      if (!file.existsSync()) return <String, dynamic>{};
      final data = jsonDecode(file.readAsStringSync()) as Map;
      return Map<String, dynamic>.from(
          (data['redirects'] as Map?) ?? <String, dynamic>{});
    }

    for (final stage in ['published', 'cleaning']) {
      test('$stage 阶段中断：roots 仍指旧根，resume 后才切新根', () async {
        await expectLater(
            relocatePixivLibrary(library.root, target, afterStage: (value) {
              if (value == stage) throw StateError('interrupted');
            }),
            throwsStateError);

        expect(hasPendingPixivRootMove, isTrue);
        // 关键：用户可见的"当前下载根"仍是旧根。
        expect(rootsFile(), isNot(contains(target)));
        expect(redirectsFile()[library.root], isNull,
            reason: 'cleaning 失败时不得提前写旧→新 redirect');
        expect(resolvePixivLibraryRoot(library.root), library.root);
        expect(File(p.join(folder.path, 'work.png')).existsSync(), isTrue);

        await resumePixivRootMove();
        expect(rootsFile(), contains(target));
        expect(resolvePixivLibraryRoot(library.root), target);
        expect(hasPendingPixivRootMove, isFalse);
      });
    }

    test('cleaning 阶段目标损坏：resume 抛错后 roots 仍旧、源完整', () async {
      await expectLater(
          relocatePixivLibrary(library.root, target, afterStage: (stage) {
            if (stage == 'cleaning') throw StateError('interrupted');
          }),
          throwsStateError);
      await File(p.join(target, folder.relativePath, 'work.png'))
          .writeAsString('partial');

      await expectLater(resumePixivRootMove(), throwsStateError);
      expect(rootsFile(), isNot(contains(target)));
      expect(File(p.join(folder.path, 'work.png')).existsSync(), isTrue,
          reason: '目标损坏时不得删源');
      expect(resolvePixivLibraryRoot(library.root), library.root);
    });

    test('目标库身份无效：在删源前抛错，源完整、roots 仍旧', () async {
      await expectLater(
          relocatePixivLibrary(library.root, target, afterStage: (stage) {
            if (stage == 'published') throw StateError('interrupted');
          }),
          throwsStateError);
      // 篡改 journal 里的 libraryId：目标身份校验必须在 cleaning 之前拦住。
      final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
      final data = jsonDecode(journal.readAsStringSync()) as Map;
      data['libraryId'] = 'not-this-library';
      journal.writeAsStringSync(jsonEncode(data));

      await expectLater(resumePixivRootMove(), throwsStateError);
      expect(File(p.join(folder.path, 'work.png')).existsSync(), isTrue,
          reason: '身份校验必须在 removeSnapshot 之前');
      expect(File(library.dbPath).existsSync(), isTrue);
      expect(rootsFile(), isNot(contains(target)));
    });

    test('cleaning 中断后 trash 仍隐藏旧根，续跑成功后才重定位', () async {
      // 预置一条 `LocalTrashStore` 记录，指向旧根下的一个路径。
      // 注意：Pixiv 自己的 `pixiv_operations` 回收站与 `LocalTrashStore` 是
      // 两套存储，`relocatePaths` 只改后者，所以这里必须直接写后者。
      final trashedPath = p.join(library.root, '壁纸', 'deleted_work.png');
      await LocalTrashStore.instance.upsert(LocalTrashRecordData(
        id: 'trash-078',
        state: localTrashStateTrashed,
        itemKind: 'pixiv_work',
        itemId: 'pixiv1',
        title: '作品',
        subtitle: '',
        cover: '',
        sourceLabel: 'Pixiv',
        originalPath: trashedPath,
        trashedPath: trashedPath,
        deletedAtMillis: 1,
        sizeBytes: 1,
        snapshotJson: '{}',
      ));

      await expectLater(
          relocatePixivLibrary(library.root, target, afterStage: (stage) {
            if (stage == 'cleaning') throw StateError('interrupted');
          }),
          throwsStateError);

      final beforeIndex = await LocalTrashStore.instance.hiddenIndex();
      expect(beforeIndex.matchesPath(trashedPath), isTrue,
          reason: 'cleaning 失败时 trash 记录仍指旧根，hiddenIndex 必须继续隐藏');

      await resumePixivRootMove();
      // 续跑成功后 trash 记录跟着根走：旧路径不再命中，新路径命中。
      final afterIndex = await LocalTrashStore.instance.hiddenIndex();
      expect(afterIndex.matchesPath(trashedPath), isFalse);
      final relocatedPath = p.join(target, '壁纸', 'deleted_work.png');
      expect(afterIndex.matchesPath(relocatedPath), isTrue);
    });

    test('debugRootMovePublishRenameFailures：成功发布时为 0', () async {
      debugRootMovePublishRenameFailures = 0;
      await relocatePixivLibrary(library.root, target);
      expect(debugRootMovePublishRenameFailures, 0);
    });

    // 复查 S4：旧用例只验证"成功为 0"，计数 seam 的**自增**路径没测。
    // 注入方式：把 `to` 预置成一个**文件** —— `copy` 段的
    // `Directory(to).existsSync()` 为 false（不会提前判冲突），但发布时
    // `Directory(temp).rename(to)` 必然失败（目录不能覆盖同名文件）。
    test('debugRootMovePublishRenameFailures：发布 rename 失败时自增并 rethrow',
        () async {
      debugRootMovePublishRenameFailures = 0;
      addTearDown(() => debugRootMovePublishRenameFailures = 0);
      await File(target).writeAsString('i-am-a-file');

      await expectLater(
        relocatePixivLibrary(library.root, target),
        throwsA(anything),
      );

      expect(debugRootMovePublishRenameFailures, 1,
          reason: '发布失败必须被计数（P2 实测要读这个值）');
      // 失败不得删源，也不得把 journal 当成已完成。
      expect(File(p.join(folder.path, 'work.png')).existsSync(), isTrue);
      expect(hasPendingPixivRootMove, isTrue);
    });
  });

  // 复制期目标保护：staging 目录与 `to` 同父目录，MediaScanner 只要看到它
  // 就会开始索引。标记必须在**第一个文件落地之前**写进 staging 根；
  // 发布 rename 之后它变成 `to/.nomedia`，会撞 `cleaning` 段的
  // `matchesSnapshot`（多一个文件 ⇒ "迁移目标已变化"），所以必须当场撤掉；
  // 最终标记仍由 `cleaned` 段的 `applyRoot(to)` 落。
  test('复制期间 staging 根已有 .nomedia；发布后撤掉，终态由 cleaned 落', () async {
    MigrationTaskController.debugUiCoalesceMsOverride = 0;
    addTearDown(() => MigrationTaskController.debugUiCoalesceMsOverride = null);
    final controller = MigrationTaskController.instance;
    final samples = <String>[];

    void listener() {
      final progress = controller.progress;
      if (progress == null ||
          progress.stage != 'copy' ||
          progress.currentEntry.isEmpty) {
        return;
      }
      // 复制进行中：journal 指向的 staging 目录应当已经带标记。
      final pending = Directory(p.dirname(target))
          .listSync(followLinks: false)
          .whereType<Directory>()
          .where((dir) => p.basename(dir.path).startsWith(
              '${p.basename(target)}.pixiv_pending_'))
          .toList();
      samples.add('entry=${progress.currentEntry} staged=${pending.length} '
          'marker=${pending.isNotEmpty && File(p.join(pending.first.path, kNoMediaFileName)).existsSync()}');
    }

    controller.addListener(listener);
    addTearDown(() => controller.removeListener(listener));

    await relocatePixivLibrary(library.root, target);

    expect(samples, isNotEmpty, reason: '必须在复制过程中取样（copy 段有一次字节上报）');
    expect(samples.first, contains('marker=true'),
        reason: '复制期间 staging 裸奔：${samples.first}');
    // 发布后标记已撤：否则 `cleaning` 段的 matchesSnapshot 会判目标已变化。
    expect(hasPendingPixivRootMove, isFalse);
    // 终态标记仍由 `cleaned` 段落。
    expect(File(p.join(target, kNoMediaFileName)).existsSync(), isTrue);
  });

  // 源根自带 `.nomedia`（上一次迁移留下的）时，它是**快照里的内容**：
  // `cleaning` 段的 `matchesSnapshot` 期望它在 `to` 里。复制期标记与内容标记
  // 必须区分开 —— 把内容标记当临时标记删掉会让迁移卡在 cleaning。
  test('源根自带 .nomedia ⇒ 复制期标记不会删掉内容标记', () async {
    File(p.join(library.root, kNoMediaFileName)).writeAsStringSync('');
    await relocatePixivLibrary(library.root, target);
    expect(File(p.join(target, kNoMediaFileName)).existsSync(), isTrue,
        reason: '源快照里的 .nomedia 必须跟着内容一起落到目标');
    expect(File(p.join(library.root, kNoMediaFileName)).existsSync(), isFalse,
        reason: '清理段按快照删源，包含 .nomedia');
    expect(hasPendingPixivRootMove, isFalse);
  });

  // 复制期标记带来的新崩溃窗口：rename 成功、journal 还停在 `copy` 时被杀，
  // `to` 里会多一个 `.nomedia`。续跑必须把它当成"复制已完成"并撤掉，
  // 而不是撞上"迁移目标内容冲突"（旧判据 `matchesSnapshot` 会因为多一个
  // 文件直接返回 false）。
  test('发布 rename 后被杀的半状态（to 完整 + .nomedia）能续跑', () async {
    await expectLater(
        relocatePixivLibrary(library.root, target, afterStage: (stage) {
          if (stage == 'copy') throw StateError('interrupted');
        }),
        throwsStateError);
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    final data = jsonDecode(journal.readAsStringSync()) as Map;
    final snapshot = Map<String, dynamic>.from(data['snapshot'] as Map);
    // 模拟"副本已写完并 rename 到 to、但还没来得及撤标记"。
    await PixivLibrary.copySnapshot(library.root, target, snapshot);
    File(p.join(target, kNoMediaFileName)).writeAsStringSync('');

    await resumePixivRootMove();

    expect(hasPendingPixivRootMove, isFalse);
    expect(File(p.join(folder.path, 'work.png')).existsSync(), isFalse,
        reason: '续跑应当一路走到 cleaning，按快照删源');
    expect(
        File(p.join(target, folder.relativePath, 'work.png'))
            .readAsStringSync(),
        'complete bytes');
    expect(File(p.join(target, kNoMediaFileName)).existsSync(), isTrue,
        reason: '终态标记仍由 cleaned 段落');
  });
}
