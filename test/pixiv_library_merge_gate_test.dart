import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart'
    show pixivDownloadDirSettingIndex;
import 'package:picakeep/foundation/pixiv_download_root.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:picakeep/foundation/pixiv_library_merge_history_barrier.dart';
import 'package:picakeep/foundation/pixiv_library_merge.dart'
    show ensurePixivLibraryMergeResumeHandlerRegistered;
import 'package:picakeep/foundation/pixiv_library_merge_models.dart'
    show kPixivLibraryMergeTaskKind;
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

class _FakeMergeQueueFence implements PixivLibraryMergeQueueFence {
  final List<PixivLibraryMergeFenceRequest> acquired =
      <PixivLibraryMergeFenceRequest>[];
  final List<PixivLibraryMergeFenceRequest> released =
      <PixivLibraryMergeFenceRequest>[];
  Completer<void>? gate;
  bool throwOnAcquire = false;

  @override
  Future<void> acquirePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request) async {
    acquired.add(request);
    final pending = gate;
    if (pending != null) await pending.future;
    if (throwOnAcquire) throw StateError('queue fence rejected');
  }

  @override
  Future<void> releasePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request) async {
    released.add(request);
  }
}

final List<Directory> _tempDirs = <Directory>[];

Future<Directory> _newTempDir(String prefix) async {
  final directory =
      await Directory.systemTemp.createTemp('pk_merge_c_${prefix}_');
  _tempDirs.add(directory);
  return directory;
}

Future<PixivLibrary> _newLibrary(String root) async {
  final library = PixivLibrary(root);
  await library.initialize();
  return library;
}

Future<MergeJournalStore> _writeMergeJournal(
  String dataPath, {
  required String source,
  required String target,
  String mergeId = 'merge-c-test',
}) async {
  final store = MergeJournalStore.forDataPath(dataPath);
  await store.writeJournal(MergeJournal(
    mergeId: mergeId,
    sourceRoot: p.normalize(p.absolute(source)),
    targetRoot: p.normalize(p.absolute(target)),
    sourceLibraryId: 'source-lib',
    targetLibraryId: 'target-lib',
    targetWritesStarted: true,
  ));
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final originalPaths = PathProviderPlatform.instance;
  late Directory workspace;

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
        ),
      );
    }
    workspace = await Directory.systemTemp.createTemp('pk_merge_gate_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
  });

  setUp(() async {
    PixivLibraryMergeGate.resetForTest();
    HistoryWriteBarrier.instance.resetForTest();
    HistoryTargetAliasRegistry.instance.resetForTest();
    for (final name in <String>[
      'pixiv_root_move.json',
      'pixiv_library_locations.json',
      'pixiv_library_merge${Platform.pathSeparator}journal.json',
      'pixiv_library_merge${Platform.pathSeparator}journal.json.part',
    ]) {
      final file = File(p.join(App.dataPath, name));
      if (await file.exists()) await file.delete();
    }
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    appdata.settings[22] = '';
    PixivLibrary.hasPendingDownloads = null;
    PixivLibrary.onFolderRenamed = null;
    PixivLibraryMergeGate.installTestAllowGuard();
  });

  tearDown(() async {
    HistoryWriteBarrier.instance.resetForTest();
    HistoryTargetAliasRegistry.instance.resetForTest();
    PixivLibraryMergeGate.resetForTest(restoreAllowGuard: true);
    PixivLibrary.hasPendingDownloads = null;
    PixivLibrary.onFolderRenamed = null;
    for (final directory in _tempDirs) {
      try {
        if (directory.existsSync()) await directory.delete(recursive: true);
      } catch (_) {
        // 临时目录尽力清理；失败不影响后续断言，也不触碰用户目录。
      }
    }
    _tempDirs.clear();
  });

  tearDownAll(() async {
    PixivLibraryMergeGate.resetForTest();
    HistoryWriteBarrier.instance.resetForTest();
    HistoryTargetAliasRegistry.instance.resetForTest();
    LocalTrashStore.instance.dispose();
    PathProviderPlatform.instance = originalPaths;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // 测试 workspace 已隔离；清不掉不掩盖真实断言。
    }
  });

  group('根写 provider / 持久屏障', () {
    test('provider 未安装时 exclusive/initialize fail-closed 且不写目录', () async {
      PixivLibraryMergeGate.resetForTest();
      expect(PixivLibrary.rootWriteBlocked, isNull);
      final temp = await _newTempDir('provider_null');
      final library = PixivLibrary(p.join(temp.path, 'library'));
      try {
        await expectLater(
          library.exclusive(() async => 'must-not-run'),
          throwsA(isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('未安装'),
          )),
        );
        await expectLater(library.initialize(), throwsA(isA<StateError>()));
        expect(Directory(library.root).existsSync(), isFalse);
        expect(
          () => library.acquireLease('root'),
          throwsA(isA<StateError>()),
        );
      } finally {
        PixivLibraryMergeGate.installTestAllowGuard();
      }
      expect(PixivLibrary.rootWriteBlocked, isNotNull);
      await library.initialize();
      expect(library.registered, isTrue);
    });

    test('集中测试 allow guard 让既有根初始化照旧工作', () async {
      expect(PixivLibraryMergeGate.instance.isTestAllowGuard, isTrue);
      expect(PixivLibrary.rootWriteBlocked, isNotNull);
      final temp = await _newTempDir('allow_guard');
      final library = await _newLibrary(p.join(temp.path, 'library'));
      expect(library.registered, isTrue);
      expect(await library.exclusive(() async => 'ok'), 'ok');
    });

    test('合并写屏障只拒写：registered/folders/pending/records 等只读查询照常', () async {
      final data = await _newTempDir('readonly_data');
      final roots = await _newTempDir('readonly_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      final library = await _newLibrary(source);
      await _writeMergeJournal(data.path, source: source, target: target);
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      expect(library.registered, isTrue);
      final folders = library.folders();
      expect(folders.map((folder) => folder.id), contains('root'));
      expect(library.pending(), isEmpty);
      expect(library.records(folders.first), isEmpty);
      expect(library.find('root', 'pixiv404'), isNull);
      await expectLater(
        library.exclusive(() async => 'must-not-write'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
    });

    test(
        '无关 Pixiv root 在 journal/hold/admission 中仍可 initialize/exclusive；相关根与不可判定仍拒',
        () async {
      final data = await _newTempDir('scope_data');
      final merged = await _newTempDir('scope_merged');
      final roots = await _newTempDir('scope_unrelated');
      final source = p.join(merged.path, 'source');
      final target = p.join(merged.path, 'target');
      final unrelatedOther = p.join(merged.path, 'unrelated');
      final journalUnrelatedLib = p.join(roots.path, 'journal_unrelated');
      final admissionUnrelatedLib = p.join(roots.path, 'admission_unrelated');
      final holdUnrelatedLib = p.join(roots.path, 'hold_unrelated');
      final store = await _writeMergeJournal(
        data.path,
        source: source,
        target: target,
      );
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      final gate = PixivLibraryMergeGate.instance;

      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(source),
        isTrue,
      );
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(
          p.join(source, 'folder', 'download.db'),
        ),
        isTrue,
      );
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(target),
        isTrue,
      );
      // 可能影响 guarded root 的祖先路径也保守算相关。
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(p.dirname(source)),
        isTrue,
      );
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(unrelatedOther),
        isFalse,
      );
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(roots.path),
        isFalse,
      );
      // merge active 但路径不可判定（空串）→ 保守相关。
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(''),
        isTrue,
      );
      expect(
        () => PixivLibraryMergeGate.ensurePixivLibraryControlAllowed(''),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(
        () => PixivLibraryMergeGate.ensurePixivLibraryControlAllowed(
          unrelatedOther,
        ),
        returnsNormally,
      );

      // valid journal pending：无关 Pixiv 库可新建、建文件夹和独占操作。
      final journalLib = await _newLibrary(journalUnrelatedLib);
      expect(journalLib.registered, isTrue);
      final folder = await journalLib.createFolder('无关库文件夹');
      expect(folder.name, '无关库文件夹');
      expect(
        await journalLib.exclusive(() async => 'journal-unrelated-ok'),
        'journal-unrelated-ok',
      );
      // 相关源/目标仍拒绝，不创建目录。
      await expectLater(
        PixivLibrary(source).initialize(),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      await expectLater(
        PixivLibrary(target).exclusive(() async => 'must-not-run'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(Directory(source).existsSync(), isFalse);
      expect(Directory(target).existsSync(), isFalse);

      // 切到 admission（queue fence 尚在等待）：无关根仍可 initialize，相关根拒绝。
      await File(store.journalPath).delete();
      final fence = _FakeMergeQueueFence()..gate = Completer<void>();
      PixivLibraryMergeGate.registerQueueFence(fence);
      final pendingLease = PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: source,
        to: target,
      );
      expect(gate.isAdmissionActive, isTrue);
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(
          admissionUnrelatedLib,
        ),
        isFalse,
      );
      final admissionLib = await _newLibrary(admissionUnrelatedLib);
      expect(admissionLib.registered, isTrue);
      expect(
        await admissionLib.exclusive(() async => 'admission-unrelated-ok'),
        'admission-unrelated-ok',
      );
      await expectLater(
        PixivLibrary(source).initialize(),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      await expectLater(
        PixivLibrary(source).exclusive(() async => 'must-not-run'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );

      fence.gate!.complete();
      final lease = await pendingLease;
      expect(lease.isHoldActive, isTrue);
      expect(gate.isHoldActive, isTrue);
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(holdUnrelatedLib),
        isFalse,
      );
      final holdLib = await _newLibrary(holdUnrelatedLib);
      expect(holdLib.registered, isTrue);
      expect(
        await holdLib.exclusive(() async => 'hold-unrelated-ok'),
        'hold-unrelated-ok',
      );
      expect(
        () => PixivLibraryMergeGate.ensureWritersAllowed(holdUnrelatedLib),
        returnsNormally,
      );
      await expectLater(
        PixivLibrary(target).exclusive(() async => 'must-not-run'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(
        () => PixivLibraryMergeGate.ensureWritersAllowed(source),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      await lease.release();
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(source),
        isFalse,
      );
    });

    test('valid journal 启动安装阻断源/目标及子路径；重启重装后仍阻断；删日志后恢复', () async {
      final data = await _newTempDir('valid_journal_data');
      final roots = await _newTempDir('valid_journal_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      final unrelated = p.join(roots.path, 'unrelated');
      final store = await _writeMergeJournal(
        data.path,
        source: source,
        target: target,
      );
      final journalBytes = await File(store.journalPath).readAsBytes();
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      final gate = PixivLibraryMergeGate.instance;
      expect(gate.isGuardInstalled, isTrue);
      expect(gate.startupPending, isTrue);
      expect(gate.startupCorrupt, isFalse);
      expect(gate.startupJournalPath, store.journalPath);
      expect(gate.hasBlockingJournal, isTrue);
      expect(PixivLibraryMergeGate.isPixivLibraryMergeActive(), isTrue);
      for (final blockedPath in <String>[
        source,
        p.join(source, 'folder', 'download.db'),
        target,
        p.join(target, 'file.jpg'),
      ]) {
        expect(
          PixivLibraryMergeGate.isPixivLibraryMergeBlocked(blockedPath),
          isTrue,
        );
        expect(
          () => PixivLibraryMergeGate.ensureWritersAllowed(blockedPath),
          throwsA(isA<PixivLibraryMergeBlocked>()),
        );
      }
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeBlocked(unrelated),
        isFalse,
      );
      PixivLibraryMergeGate.ensureWritersAllowed(unrelated);
      await expectLater(
        PixivLibrary(source).initialize(),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(Directory(source).existsSync(), isFalse);
      expect(
        () => PixivLibrary(source).acquireLease('root'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );

      // 重启模拟：清掉内存态并重新 installAtStartup，持久 journal 仍阻挡。
      PixivLibraryMergeGate.resetForTest();
      expect(PixivLibrary.rootWriteBlocked, isNull);
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeBlocked(
          p.join(source, 'download.db'),
        ),
        isTrue,
      );
      expect(File(store.journalPath).existsSync(), isTrue);
      expect(await File(store.journalPath).readAsBytes(), journalBytes);

      await File(store.journalPath).delete();
      expect(gate.hasBlockingJournal, isFalse);
      await PixivLibrary(source).initialize();
      expect(PixivLibrary(source).registered, isTrue);
    });

    test('损坏/不支持版本的 journal 保守阻断已知 Pixiv 根且不删除日志', () async {
      final payloads = <String, String>{
        'corrupt': '{ this is not json',
        'unsupported':
            jsonEncode(<String, Object?>{'schemaVersion': 999, 'mergeId': 'm'}),
      };
      for (final entry in payloads.entries) {
        final data = await _newTempDir('bad_journal_${entry.key}');
        final rootParent = await _newTempDir('bad_journal_root_${entry.key}');
        final externalRoot = p.join(rootParent.path, 'pixiv_library');
        final libraryPath = p.join(externalRoot, 'library');
        final unrelatedParent =
            await _newTempDir('bad_journal_unrelated_${entry.key}');
        final store = MergeJournalStore.forDataPath(data.path);
        File(store.journalPath).parent.createSync(recursive: true);
        File(store.journalPath).writeAsStringSync(entry.value);
        File(p.join(data.path, 'pixiv_library_locations.json'))
            .writeAsStringSync(jsonEncode(<String, Object?>{
          'roots': <String>[externalRoot],
          'redirects': <String, String>{},
        }));
        final before = await File(store.journalPath).readAsBytes();
        await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
        final gate = PixivLibraryMergeGate.instance;
        expect(gate.startupPending, isFalse, reason: entry.key);
        expect(gate.startupCorrupt, isTrue, reason: entry.key);
        expect(
          PixivLibraryMergeGate.isPixivLibraryMergeBlocked(
            p.join(externalRoot, 'download.db'),
          ),
          isTrue,
          reason: entry.key,
        );
        expect(
          PixivLibraryMergeGate.isPixivLibraryMergeBlocked(
            p.join(data.path, 'download_pixiv', 'download.db'),
          ),
          isTrue,
          reason: entry.key,
        );
        expect(
          PixivLibraryMergeGate.isPixivLibraryMergeBlocked(
            p.join(unrelatedParent.path, 'not_pixiv.db'),
          ),
          isFalse,
          reason: entry.key,
        );
        await expectLater(
          PixivLibrary(libraryPath).initialize(),
          throwsA(isA<PixivLibraryMergeBlocked>()),
        );
        expect(Directory(libraryPath).existsSync(), isFalse);
        // 损坏/不支持版本时无法判定源/目标：即使是从 locations 看不出相关的
        // 新 Pixiv 根，PixivLibrary 新控制也保守拒绝，不能把未知当无关。
        final unknownPixivLibrary =
            p.join(unrelatedParent.path, 'unknown_pixiv_library');
        expect(
          PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(
            unknownPixivLibrary,
          ),
          isTrue,
          reason: entry.key,
        );
        await expectLater(
          PixivLibrary(unknownPixivLibrary).initialize(),
          throwsA(isA<PixivLibraryMergeBlocked>()),
        );
        expect(Directory(unknownPixivLibrary).existsSync(), isFalse);
        expect(await File(store.journalPath).readAsBytes(), before);
        // 损坏日志不自动清除；下一次启动仍能看到同一个文件。
        expect(File(store.journalPath).existsSync(), isTrue);
        PixivLibraryMergeGate.resetForTest();
      }
    });

    test('生产 installAtStartup 对损坏 journal 还阻断当前 settings 的外部 Pixiv 根',
        () async {
      final external = await _newTempDir('corrupt_settings_root');
      final configuredRoot = p.join(external.path, 'pixiv');
      appdata.settings[pixivDownloadDirSettingIndex] = configuredRoot;
      final store = MergeJournalStore.forDataPath(App.dataPath);
      File(store.journalPath).parent.createSync(recursive: true);
      File(store.journalPath).writeAsStringSync('{bad');
      await PixivLibraryMergeGate.installAtStartup();
      expect(PixivLibraryMergeGate.instance.startupCorrupt, isTrue);
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeBlocked(
          p.join(configuredRoot, 'download.db'),
        ),
        isTrue,
      );
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeBlocked(
          p.join(external.path, 'unrelated'),
        ),
        isFalse,
      );
      await File(store.journalPath).delete();
      appdata.settings[pixivDownloadDirSettingIndex] = '';
    });

    test(
        'locations 的 M2 判断与 merge 判断合取；allowRootMigration 不绕 merge；维护 deferred',
        () async {
      final temp = await _newTempDir('combo_guard');
      final m2From = p.join(temp.path, 'm2_from');
      final m2To = p.join(temp.path, 'm2_to');
      final mergeSource = p.join(temp.path, 'merge_source');
      final mergeTarget = p.join(temp.path, 'merge_target');
      final unrelated = p.join(temp.path, 'unrelated');
      final rootJournal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
      rootJournal.writeAsStringSync(jsonEncode(<String, Object?>{
        'from': m2From,
        'to': m2To,
        'stage': 'preparing',
      }));
      final store = await _writeMergeJournal(
        App.dataPath,
        source: mergeSource,
        target: mergeTarget,
      );
      await PixivLibraryMergeGate.installAtStartup(dataPath: App.dataPath);
      // 读取 locations 会触发 _configureWriteBarrier（原来会覆盖 provider）。
      redirectsSnapshot();
      expect(PixivLibrary.rootWriteBlocked, isNotNull);
      expect(PixivLibrary.rootWriteBlocked!(m2From), isTrue);
      expect(PixivLibrary.rootWriteBlocked!(m2To), isTrue);
      expect(PixivLibrary.rootWriteBlocked!(mergeSource), isTrue);
      expect(PixivLibrary.rootWriteBlocked!(mergeTarget), isTrue);
      expect(PixivLibrary.rootWriteBlocked!(unrelated), isFalse);

      // 无关 Pixiv 根在 merge active 时继续可用；allowRootMigration 仍只绕
      // 该根自己的 M2 provider。真正 M2 入口的全局 merge 守卫不受影响。
      expect(
        await PixivLibrary(m2From).exclusive(
          () async => 'm2-bypass-ok',
          allowRootMigration: true,
        ),
        'm2-bypass-ok',
      );
      // 相关根即使传 allowRootMigration 也不能绕 merge。
      await expectLater(
        PixivLibrary(mergeSource).exclusive(
          () async => 'must-not-run',
          allowRootMigration: true,
        ),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      final maintenance = await PixivLibrary(mergeSource).maintain();
      expect(maintenance.deferredReason, 'root-migration');
      expect(maintenance.compacted, 0);

      await File(store.journalPath).delete();
      // merge 去掉后 M2 provider 仍在；合取不是覆盖。
      expect(PixivLibrary.rootWriteBlocked!(m2From), isTrue);
      expect(PixivLibrary.rootWriteBlocked!(mergeSource), isFalse);
      expect(PixivLibrary.rootWriteBlocked!(unrelated), isFalse);
      // 没有 merge 时 allowRootMigration 仍只绕 M2 屏障（旧 M2 行为不变）。
      expect(
        await PixivLibrary(m2From).exclusive(
          () async => 'm2-bypass-ok',
          allowRootMigration: true,
        ),
        'm2-bypass-ok',
      );
    });

    test('M2/M1/remember 入口在 merge journal 存在时拒绝且不产生写', () async {
      final temp = await _newTempDir('entry_guards');
      final sourceLib = await _newLibrary(p.join(temp.path, 'source'));
      final target = p.join(temp.path, 'target');
      final oldRoot = p.join(temp.path, 'old_root');
      final settingsBefore = appdata.settings[pixivDownloadDirSettingIndex];
      final dbBefore = await File(sourceLib.dbPath).readAsBytes();
      final store = await _writeMergeJournal(
        App.dataPath,
        source: sourceLib.root,
        target: target,
      );
      await PixivLibraryMergeGate.installAtStartup(dataPath: App.dataPath);

      await expectLater(
        relocatePixivLibrary(sourceLib.root, target),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(Directory(target).existsSync(), isFalse);
      expect(
        File(p.join(App.dataPath, 'pixiv_root_move.json')).existsSync(),
        isFalse,
      );
      await expectLater(
        resumePixivRootMove(),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      await expectLater(
        migratePixivDownloadEntries(fromRoot: oldRoot, toRoot: target),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      await expectLater(
        const PixivLegacyMigrationCheckpoint().resume(),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(Directory(oldRoot).existsSync(), isFalse);
      expect(Directory(target).existsSync(), isFalse);
      expect(() => rememberPixivLibrary(sourceLib.root),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(
        File(p.join(App.dataPath, 'pixiv_library_locations.json')).existsSync(),
        isFalse,
      );
      expect(await File(sourceLib.dbPath).readAsBytes(), dbBefore);
      expect(
        appdata.settings[pixivDownloadDirSettingIndex],
        settingsBefore,
      );
      expect(File(store.journalPath).existsSync(), isTrue);
    });

    test('waitUntilWritersAllowed 等待直到 journal 消失', () async {
      final data = await _newTempDir('wait_data');
      final roots = await _newTempDir('wait_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      final store = await _writeMergeJournal(
        data.path,
        source: source,
        target: target,
      );
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      var completed = false;
      final waiting = PixivLibraryMergeGate.waitUntilWritersAllowed(
        p.join(source, 'download.db'),
        operation: 'wait-test',
        retryDelay: const Duration(milliseconds: 5),
      ).then((_) => completed = true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(completed, isFalse);
      await File(store.journalPath).delete();
      await waiting.timeout(const Duration(seconds: 2));
      expect(completed, isTrue);
    });
  });

  group('合并租约 / 队列 fence 接口 / owner 能力', () {
    test('acquire 同步 admission 后两阶段 hold；并发 acquire 被拒；release 清自有状态',
        () async {
      final data = await _newTempDir('lease_data');
      final rootTemp = await _newTempDir('lease_roots');
      final sourceLib = await _newLibrary(p.join(rootTemp.path, 'source'));
      final target = p.join(rootTemp.path, 'target');
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      final fence = _FakeMergeQueueFence()..gate = Completer<void>();
      PixivLibraryMergeGate.registerQueueFence(fence);
      final first = PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: sourceLib.root,
        to: target,
      );
      final gate = PixivLibraryMergeGate.instance;
      expect(gate.hasActiveLease, isTrue);
      expect(gate.isAdmissionActive, isTrue);
      expect(gate.isHoldActive, isFalse);
      expect(PixivLibraryMergeGate.isPixivLibraryMergeActive(), isTrue);
      expect(fence.acquired.length, 1);
      expect(
          fence.acquired.single.from, p.normalize(p.absolute(sourceLib.root)));
      expect(fence.acquired.single.to, p.normalize(p.absolute(target)));
      expect(fence.acquired.single.resuming, isFalse);
      // admission 阶段不提前伪装为 root hold。
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeBlocked(sourceLib.root),
        isFalse,
      );
      final admissionDbBefore = await File(sourceLib.dbPath).readAsBytes();
      // 新开始的 PixivLibrary 控制从 admission 起就拒绝，且失败路径不能触发维护写。
      await expectLater(
        sourceLib.exclusive(() async => 'must-not-run'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      final admissionMaintenance = await sourceLib.maintain();
      expect(admissionMaintenance.deferredReason, 'root-migration');
      expect(
        await File(sourceLib.dbPath).readAsBytes(),
        admissionDbBefore,
      );
      await expectLater(
        PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: sourceLib.root,
          to: target,
        ),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      fence.gate!.complete();
      final lease = await first;
      expect(lease.isHoldActive, isTrue);
      expect(gate.isHoldActive, isTrue);
      expect(gate.isAdmissionActive, isFalse);
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeBlocked(sourceLib.root),
        isTrue,
      );
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeBlocked(target),
        isTrue,
      );
      await expectLater(
        sourceLib.exclusive(() async => 'must-not-run'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      final maintenance = await sourceLib.maintain();
      expect(maintenance.deferredReason, 'root-migration');
      await lease.release();
      await lease.release();
      expect(gate.hasActiveLease, isFalse);
      expect(fence.released.length, 1);
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeBlocked(sourceLib.root),
        isFalse,
      );
      expect(await sourceLib.exclusive(() async => 'after-release'),
          'after-release');
    });

    test('队列 fence 未注册或 acquire 拒绝时 admission 回滚，可重新 acquire', () async {
      final data = await _newTempDir('failed_lease_data');
      final roots = await _newTempDir('failed_lease_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      PixivLibraryMergeGate.registerQueueFence(null);
      await expectLater(
        PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source,
          to: target,
        ),
        throwsA(isA<StateError>()),
      );
      expect(PixivLibraryMergeGate.instance.hasActiveLease, isFalse);
      await expectLater(
        PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source,
          to: source,
        ),
        throwsA(isA<StateError>()),
      );

      final rejecting = _FakeMergeQueueFence()..throwOnAcquire = true;
      PixivLibraryMergeGate.registerQueueFence(rejecting);
      await expectLater(
        PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source,
          to: target,
        ),
        throwsA(isA<StateError>()),
      );
      expect(PixivLibraryMergeGate.instance.hasActiveLease, isFalse);
      expect(PixivLibraryMergeGate.instance.isAdmissionActive, isFalse);
      expect(PixivLibraryMergeGate.isPixivLibraryMergeBlocked(source), isFalse);
      expect(rejecting.released, isEmpty);

      final good = _FakeMergeQueueFence();
      PixivLibraryMergeGate.registerQueueFence(good);
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: source,
        to: target,
      );
      expect(lease.isHoldActive, isTrue);
      await lease.release();
      expect(good.released.length, 1);
    });

    test('resuming 校验 journal 与源/目标一致；不自动恢复；M2 日志/其它迁移任务阻止 acquire', () async {
      final data = await _newTempDir('resume_lease_data');
      final roots = await _newTempDir('resume_lease_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      final wrong = p.join(roots.path, 'wrong');
      final store = await _writeMergeJournal(
        data.path,
        source: source,
        target: target,
        mergeId: 'merge-resume-test',
      );
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      final fence = _FakeMergeQueueFence();
      PixivLibraryMergeGate.registerQueueFence(fence);
      await expectLater(
        PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source,
          to: target,
        ),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      await expectLater(
        PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source,
          to: wrong,
          resuming: true,
        ),
        throwsA(isA<StateError>()),
      );
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: source,
        to: target,
        resuming: true,
      );
      expect(lease.resuming, isTrue);
      expect(fence.acquired.single.resuming, isTrue);
      await lease.release();
      expect(
        PixivLibraryMergeGate.isPixivLibraryMergeBlocked(source),
        isTrue,
      );

      await File(store.journalPath).delete();
      await expectLater(
        PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source,
          to: target,
          resuming: true,
        ),
        throwsA(isA<StateError>()),
      );
      // M2 journal 存在时，即使没有 merge journal 也拒绝新建租约。
      await File(p.join(data.path, 'pixiv_root_move.json')).writeAsString('{}');
      await expectLater(
        PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
          from: source,
          to: target,
        ),
        throwsA(isA<StateError>()),
      );
      await File(p.join(data.path, 'pixiv_root_move.json')).delete();

      final controller = MigrationTaskController.instance;
      expect(controller.isRunning, isFalse);
      final handle = controller.begin(
        kind: 'other_migration',
        source: source,
        target: target,
        total: 1,
      );
      try {
        await expectLater(
          PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
            from: source,
            to: target,
          ),
          throwsA(isA<StateError>()),
        );
      } finally {
        handle.finish();
      }
      final afterTask =
          await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
              from: source, to: target);
      expect(afterTask.isHoldActive, isTrue);
      await afterTask.release();
    });

    test('merge-owner capability 仅本次 source/target + hold 有效，且不支持伪造/释放后复用',
        () async {
      final data = await _newTempDir('owner_data');
      final roots = await _newTempDir('owner_roots');
      final sourceLib = await _newLibrary(p.join(roots.path, 'source'));
      final otherLib = await _newLibrary(p.join(roots.path, 'other'));
      final target = p.join(roots.path, 'target');
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      PixivLibraryMergeGate.registerQueueFence(_FakeMergeQueueFence());
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: sourceLib.root,
        to: target,
      );
      expect(
        () => lease.ownerCapabilityFor(p.join(roots.path, 'not-a-root')),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        sourceLib.exclusiveAsMergeOwner(null, () async => 'must-not-run'),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        sourceLib.exclusive(() async => 'must-not-run',
            allowRootMigration: true),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      final capability = lease.ownerCapabilityFor(sourceLib.root);
      expect(
        await sourceLib.exclusiveAsMergeOwner(
          capability,
          () async => 'owner-ok',
        ),
        'owner-ok',
      );
      await expectLater(
        otherLib.exclusiveAsMergeOwner(capability, () async => 'must-not-run'),
        throwsA(isA<StateError>()),
      );
      await lease.release();
      await expectLater(
        sourceLib.exclusiveAsMergeOwner(
          capability,
          () async => 'must-not-run',
        ),
        throwsA(isA<StateError>()),
      );
      expect(
        await sourceLib.exclusive(() async => 'normal-after-release'),
        'normal-after-release',
      );
    });
  });

  group('扫描/封面读写屏障 PixivLibraryMergeBarrier', () {
    test('writer 预留后等现有 reader、阻止新 reader；writer 内不可重入 reader；结束后等待者恢复',
        () async {
      final data = await _newTempDir('scan_barrier_data');
      final roots = await _newTempDir('scan_barrier_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      final barrier = PixivLibraryMergeBarrier.instance;
      final events = <String>[];
      final readerStarted = Completer<void>();
      final releaseReader = Completer<void>();
      final reader = barrier.runShared<String>(() async {
        events.add('reader-start');
        readerStarted.complete();
        await releaseReader.future;
        events.add('reader-end');
        return 'read';
      });
      await readerStarted.future;
      expect(barrier.activeReaders, 1);
      // reader 必须在 merge lease/journal 之前已经进入（D 要等的在飞扫描）。
      PixivLibraryMergeGate.registerQueueFence(_FakeMergeQueueFence());
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: source,
        to: target,
      );
      final writer = barrier.runExclusive<String>(lease, () async {
        events.add('writer-start');
        expect(barrier.hasActiveWriter, isTrue);
        await expectLater(
          barrier.runShared(() async => 1),
          throwsA(isA<StateError>()),
        );
        await Future<void>.delayed(Duration.zero);
        // 与 D 的完成顺序一致：删 journal/释放 gate 后再结束 writer 回调。
        await lease.release();
        events.add('writer-end');
        return 'write';
      });
      await Future<void>.delayed(Duration.zero);
      expect(barrier.hasPendingWriter, isTrue);
      expect(events, <String>['reader-start']);
      var laterRan = false;
      final laterReader = barrier.runShared<String>(() async {
        laterRan = true;
        events.add('later-reader');
        return 'later';
      });
      await Future<void>.delayed(Duration.zero);
      expect(laterRan, isFalse);
      releaseReader.complete();
      expect(await reader, 'read');
      expect(await writer, 'write');
      expect(await laterReader, 'later');
      expect(laterRan, isTrue);
      expect(events, <String>[
        'reader-start',
        'reader-end',
        'writer-start',
        'writer-end',
        'later-reader',
      ]);
      expect(barrier.hasActiveWriter, isFalse);
      expect(barrier.activeReaders, 0);
    });

    test(
        '无活跃 writer 的 pending lease/journal 时 reader 跳过且不执行；释放/删日志/失效 lease 的 writer 被拒',
        () async {
      final data = await _newTempDir('scan_skip_data');
      final roots = await _newTempDir('scan_skip_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      final store = await _writeMergeJournal(
        data.path,
        source: source,
        target: target,
      );
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      final barrier = PixivLibraryMergeBarrier.instance;
      var runs = 0;
      expect(
        await barrier.runShared<String>(() async {
          runs++;
          return 'must-not-run';
        }),
        isNull,
      );
      expect(runs, 0);

      await File(store.journalPath).delete();
      expect(
        await barrier.runShared<String>(() async {
          runs++;
          return 'ok';
        }),
        'ok',
      );
      expect(runs, 1);

      PixivLibraryMergeGate.registerQueueFence(_FakeMergeQueueFence());
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: source,
        to: target,
      );
      expect(
        await barrier.runShared<String>(() async {
          runs++;
          return 'must-not-run';
        }),
        isNull,
      );
      expect(runs, 1);
      await lease.release();
      await expectLater(
        barrier.runExclusive(lease, () async => 'must-not-run'),
        throwsA(isA<PixivLibraryMergeBlocked>()),
      );
      expect(
        await barrier.runShared<String>(() async {
          runs++;
          return 'after-release';
        }),
        'after-release',
      );
      expect(runs, 2);
    });
  });

  group('启动安装 / checkpoint', () {
    test('D 的启动 handler 注册入口幂等，只注册不自动 resume', () {
      PixivLibraryMergeGate.resetForTest();
      expect(PixivLibraryMergeGate.registeredResumeHandler, isNull);
      ensurePixivLibraryMergeResumeHandlerRegistered();
      final first = PixivLibraryMergeGate.registeredResumeHandler;
      expect(first, isNotNull);
      ensurePixivLibraryMergeResumeHandlerRegistered();
      expect(
        identical(PixivLibraryMergeGate.registeredResumeHandler, first),
        isTrue,
      );
    });

    test('installAtStartup 无 journal 也安装 provider/checkpoint，不写文件、不自动 resume',
        () async {
      final data = await _newTempDir('startup_empty');
      var resumeCalls = 0;
      PixivLibraryMergeGate.registerResumeHandler(() async {
        resumeCalls++;
      });
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      final gate = PixivLibraryMergeGate.instance;
      expect(data.listSync(), isEmpty);
      expect(gate.isGuardInstalled, isTrue);
      expect(gate.startupPending, isFalse);
      expect(gate.startupCorrupt, isFalse);
      expect(gate.hasBlockingJournal, isFalse);
      expect(PixivLibrary.rootWriteBlocked, isNotNull);
      expect(
        MigrationTaskController.instance.checkpointFor(
          kPixivLibraryMergeTaskKind,
        ),
        isNotNull,
      );
      expect(resumeCalls, 0);
      final libTemp = await _newTempDir('startup_library');
      final library = await _newLibrary(p.join(libTemp.path, 'library'));
      expect(library.registered, isTrue);
    });

    test(
        'checkpoint hasPending 只读 journal（含损坏）；未注册 handler 的 resume 明确失败；注册后只显式触发',
        () async {
      final data = await _newTempDir('checkpoint_data');
      final roots = await _newTempDir('checkpoint_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      final store = await _writeMergeJournal(
        data.path,
        source: source,
        target: target,
        mergeId: 'merge-checkpoint-test',
      );
      var resumeCalls = 0;
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      expect(resumeCalls, 0);
      final checkpoint = MigrationTaskController.instance
          .checkpointFor(kPixivLibraryMergeTaskKind)!;
      expect(await checkpoint.hasPending(), isTrue);
      await expectLater(
        checkpoint.resume(),
        throwsA(isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('尚未注册'),
        )),
      );
      expect(resumeCalls, 0);
      PixivLibraryMergeGate.registerResumeHandler(() async {
        resumeCalls++;
      });
      await checkpoint.resume();
      expect(resumeCalls, 1);
      // 损坏/不支持版本仍是 pending，不能静默当没有；也不删日志。
      await File(store.journalPath).writeAsString('{broken');
      expect(await checkpoint.hasPending(), isTrue);
      expect(File(store.journalPath).existsSync(), isTrue);
      await File(store.journalPath).writeAsString(
        jsonEncode(<String, Object?>{'schemaVersion': 999}),
      );
      expect(await checkpoint.hasPending(), isTrue);
      await File(store.journalPath).delete();
      expect(await checkpoint.hasPending(), isFalse);
    });

    test(
        'main.dart GUI 与 headless 两入口均在 App.init 后、settings/cover/foundation 前安装启动屏障',
        () async {
      final source = await File('lib/main.dart').readAsString();
      String slice(String start, String end) {
        final from = source.indexOf(start);
        final to = source.indexOf(end, from + 1);
        expect(from, greaterThanOrEqualTo(0), reason: start);
        expect(to, greaterThan(from), reason: end);
        return source.substring(from, to);
      }

      final headless = slice(
        'Future<void> _runHeadlessServer(',
        'String? _resolveHeadlessDataPathOverride(',
      );
      var previous = -1;
      for (final marker in <String>[
        'await App.init(',
        'await PixivLibraryMergeGate.installAtStartup();',
        'ensurePixivLibraryMergeResumeHandlerRegistered();',
        'await appdata.readEssentialData();',
        'await initializeCoverLifecycle();',
        'await _initializeOnlineFoundation();',
      ]) {
        final index = headless.indexOf(marker);
        expect(index, greaterThan(previous), reason: 'headless: $marker');
        previous = index;
      }

      final gui = slice(
        'Future<void> _initializeApplication()',
        'Future<void> _initializeOnlineFoundation()',
      );
      previous = -1;
      for (final marker in <String>[
        'await App.init();',
        'await PixivLibraryMergeGate.installAtStartup();',
        'ensurePixivLibraryMergeResumeHandlerRegistered();',
        'await appdata.readEssentialData();',
        'registerMigrationCheckpoints();',
        'await initializeCoverLifecycle();',
        'await _initializeOnlineFoundation();',
      ]) {
        final index = gui.indexOf(marker);
        expect(index, greaterThan(previous), reason: 'GUI: $marker');
        previous = index;
      }
      expect(
        'PixivLibraryMergeGate.installAtStartup()'.allMatches(source).length,
        2,
      );
      expect(
        'ensurePixivLibraryMergeResumeHandlerRegistered()'
            .allMatches(source)
            .length,
        2,
      );
      // main 只注册显式恢复 handler，不直接调用 resume。
      expect(source.contains('resumePixivLibraryMerge('), isFalse);
    });
  });

  group('HistoryWriteBarrier / HistoryTargetAliasRegistry', () {
    test('arm 前普通写可入；arm 后 FIFO 排队不丢；writer 持有期间不执行；release 后按最终 alias 写',
        () async {
      final registry = HistoryTargetAliasRegistry();
      final barrier = HistoryWriteBarrier(
        aliasRegistry: registry,
        mergePending: () => false,
      );
      final order = <String>[];
      final started = Completer<void>();
      final unblock = Completer<void>();
      final first = barrier.runAsyncWrite<String>('old-1', (target) async {
        order.add('start:$target');
        started.complete();
        await unblock.future;
        order.add('end:$target');
        return 'first';
      });
      await started.future;
      expect(barrier.inFlightCount, 1);
      expect(order, <String>['start:old-1']);

      barrier.arm('merge-a');
      final second = barrier.runAsyncWrite<String>('old-2', (target) async {
        order.add('second:$target');
        return 'second';
      });
      final third = barrier.runAsyncWrite<String>('old-3', (target) async {
        order.add('third:$target');
        return 'third';
      });
      await Future<void>.delayed(Duration.zero);
      expect(order, <String>['start:old-1']);
      final acquiring = barrier.acquireMergeWriter();
      await Future<void>.delayed(Duration.zero);
      expect(barrier.isArmed, isTrue);
      expect(barrier.isWriterHeld, isFalse);

      unblock.complete();
      expect(await first, 'first');
      await acquiring;
      expect(barrier.isWriterHeld, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(order, <String>['start:old-1', 'end:old-1']);
      expect(barrier.inFlightCount, 0);

      registry.registerAll(<String, String>{
        'old-2': 'new-2-final',
        'old-3': 'new-3-final',
      });
      final releasing = barrier.releaseAfterCutoverAndDrain();
      expect(await second, 'second');
      expect(await third, 'third');
      await releasing;
      expect(order, <String>[
        'start:old-1',
        'end:old-1',
        'second:new-2-final',
        'third:new-3-final',
      ]);
      expect(barrier.isIdle, isTrue);
      // alias 表保留到进程结束；cutover 后普通新写仍解析到最终 target。
      expect(
        await barrier.runAsyncWrite<String>(
          'old-2',
          (target) async => target,
        ),
        'new-2-final',
      );
      expect(registry.resolve('old-3'), 'new-3-final');
    });

    test('alias 传递解析 A→B→C；重复登记幂等；冲突原子失败；环与超深拒绝', () {
      final registry = HistoryTargetAliasRegistry();
      registry.registerAll(<String, String>{'A': 'B', 'B': 'C'});
      expect(registry.resolve('A'), 'C');
      expect(registry.resolve('B'), 'C');
      expect(registry.resolve('C'), 'C');
      expect(registry.resolve('online-illust-id'), 'online-illust-id');
      expect(registry.directTargetOf('A'), 'B');
      expect(registry.length, 2);
      registry.register('A', 'B');
      expect(registry.length, 2);
      expect(
        () => registry.register('A', 'D'),
        throwsA(isA<HistoryAliasResolutionException>()),
      );
      expect(registry.resolve('A'), 'C');
      expect(
        () => registry.registerAll(<String, String>{'X': 'Y', 'B': 'D'}),
        throwsA(isA<HistoryAliasResolutionException>()),
      );
      expect(registry.containsKey('X'), isFalse);

      final cycle = HistoryTargetAliasRegistry();
      cycle.registerAll(<String, String>{'A': 'B', 'B': 'A'});
      expect(
        () => cycle.resolve('A'),
        throwsA(isA<HistoryAliasResolutionException>()
            .having((error) => error.cycle, 'cycle', isTrue)),
      );

      final deep = HistoryTargetAliasRegistry();
      const max = HistoryTargetAliasRegistry.maxChainDepth;
      for (var i = 0; i < max; i++) {
        deep.register('t$i', 't${i + 1}');
      }
      expect(deep.resolve('t0'), 't$max');
      deep.register('t$max', 't${max + 1}');
      expect(
        () => deep.resolve('t0'),
        throwsA(isA<HistoryAliasResolutionException>()
            .having((error) => error.cycle, 'cycle', isFalse)),
      );
    });

    test('alias 在空闲写时解析最终 target；冲突旧 target 在 release 后仍拒绝且不调用 body', () async {
      final registry = HistoryTargetAliasRegistry()
        ..registerAll(<String, String>{'A': 'B', 'B': 'C'});
      final barrier = HistoryWriteBarrier(
        aliasRegistry: registry,
        mergePending: () => false,
      );
      expect(
        await barrier.runAsyncWrite<String>('A', (target) async => target),
        'C',
      );
      barrier.arm('m', blockedOldTargets: <String>{'conflict-old'});
      await barrier.acquireMergeWriter();
      await barrier.releaseAfterCutoverAndDrain();
      expect(barrier.isIdle, isTrue);
      var bodyCalls = 0;
      await expectLater(
        barrier.runAsyncWrite<String>('conflict-old', (target) async {
          bodyCalls++;
          return target;
        }),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(bodyCalls, 0);
      expect(barrier.resolveWriteTarget('A'), 'C');
      expect(barrier.blockedOldTargets, contains('conflict-old'));
    });

    test('runAsyncWrite 防重入；runAsMergeOwner 仅当前 writer/mergeId 且内部不能再进公共写',
        () async {
      final barrier = HistoryWriteBarrier(
        aliasRegistry: HistoryTargetAliasRegistry(),
        mergePending: () => false,
      );
      await expectLater(
        barrier.runAsyncWrite<String>('A', (target) async {
          return await barrier.runAsyncWrite<String>(
              'B', (inner) async => inner);
        }),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(barrier.inFlightCount, 0);
      expect(barrier.isIdle, isTrue);
      await expectLater(
        barrier.runAsMergeOwner('m', () async => 1),
        throwsA(isA<StateError>()),
      );
      barrier.arm('m');
      await barrier.acquireMergeWriter();
      expect(await barrier.runAsMergeOwner('m', () async => 41), 41);
      await expectLater(
        barrier.runAsMergeOwner('other', () async => 1),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        barrier.runAsMergeOwner('m', () async {
          return await barrier.runAsyncWrite<String>(
              'A', (target) async => target);
        }),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      await expectLater(
        barrier.acquireMergeWriter(),
        throwsA(isA<StateError>()),
      );
      await barrier.releaseAfterCutoverAndDrain();
      expect(barrier.isIdle, isTrue);
    });

    test('runPreArmOperation 计入在飞 init 等待；arm 后普通 init 被拒', () async {
      final barrier = HistoryWriteBarrier(
        aliasRegistry: HistoryTargetAliasRegistry(),
        mergePending: () => false,
      );
      final started = Completer<void>();
      final unblock = Completer<void>();
      final initializing = barrier.runPreArmOperation<String>(() async {
        started.complete();
        await unblock.future;
        return 'init';
      });
      await started.future;
      expect(barrier.inFlightCount, 1);
      barrier.arm('m');
      final acquiring = barrier.acquireMergeWriter();
      await Future<void>.delayed(Duration.zero);
      expect(barrier.isWriterHeld, isFalse);
      unblock.complete();
      expect(await initializing, 'init');
      await acquiring;
      expect(barrier.isWriterHeld, isTrue);
      await expectLater(
        barrier.runPreArmOperation(() async => 1),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      await barrier.releaseAfterCutoverAndDrain();
      expect(barrier.isIdle, isTrue);
      expect(barrier.inFlightCount, 0);
    });

    test('release 核对预期 alias 无缺漏；缺项不释放 writer；补齐后才 drain', () async {
      final registry = HistoryTargetAliasRegistry();
      final barrier = HistoryWriteBarrier(
        aliasRegistry: registry,
        mergePending: () => false,
      );
      barrier.arm('m', oldToNewMappings: <String, String>{'old': 'new'});
      await barrier.acquireMergeWriter();
      await expectLater(
        barrier.releaseAfterCutoverAndDrain(),
        throwsA(isA<StateError>()),
      );
      expect(barrier.isWriterHeld, isTrue);
      registry.register('old', 'new');
      await barrier.releaseAfterCutoverAndDrain();
      expect(barrier.isIdle, isTrue);
    });

    test('排队的单个写失败不影响后续 FIFO 写完成', () async {
      final barrier = HistoryWriteBarrier(
        aliasRegistry: HistoryTargetAliasRegistry(),
        mergePending: () => false,
      );
      barrier.arm('m');
      await barrier.acquireMergeWriter();
      final bad = barrier.runAsyncWrite<String>(
        'old-bad',
        (target) async => throw StateError('bad-body'),
      );
      final good = barrier.runAsyncWrite<String>(
        'old-good',
        (target) async => 'good:$target',
      );
      final releasing = barrier.releaseAfterCutoverAndDrain();
      await expectLater(bad, throwsA(isA<StateError>()));
      expect(await good, 'good:old-good');
      await releasing;
      expect(barrier.isIdle, isTrue);
    });

    test(
        'active lease + idle barrier 允许普通写/真实 add/save；arm 后等待在飞并排队；无 lease journal pending 仍拒绝',
        () async {
      final data = await _newTempDir('prearm_data');
      final roots = await _newTempDir('prearm_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      final barrier = HistoryWriteBarrier.instance;
      expect(barrier.isIdle, isTrue);
      PixivLibraryMergeGate.registerQueueFence(_FakeMergeQueueFence());
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: source,
        to: target,
      );
      expect(PixivLibraryMergeGate.instance.isHoldActive, isTrue);
      expect(barrier.isIdle, isTrue);
      expect(barrier.isMergePending, isFalse);
      // 仅 lease、尚无 journal（D 的 start 早期）：普通写也放行。
      expect(
        await barrier.runAsyncWrite<String>(
          'pre-arm-no-journal',
          (resolved) async => resolved,
        ),
        'pre-arm-no-journal',
      );

      final store = await _writeMergeJournal(
        data.path,
        source: source,
        target: target,
      );
      // active lease + journal = 本次合并的条目阶段：普通写允许，删除仍拒绝。
      expect(barrier.isIdle, isTrue);
      expect(barrier.isMergePending, isFalse);
      await expectLater(
        Future<void>.sync(barrier.ensureDeletesAllowed),
        throwsA(isA<HistoryWriteBlocked>()),
      );

      final db = sqlite3.openInMemory();
      final manager = HistoryManager.withDatabasesForTesting(db);
      const historyTarget =
          'local_download::pixiv_folder::lib-prearm::root::pixiv7';
      try {
        expect(() => manager.ensureImportAllowed(), returnsNormally);
        manager.ensureWritableForDirectWrite();
        await manager.addHistory(History(
          const HistoryType(6),
          DateTime.fromMillisecondsSinceEpoch(1000),
          '合并中阅读',
          '',
          '',
          1,
          2,
          historyTarget,
          const <int>{1},
          3,
        ));
        expect(manager.find(historyTarget), isNotNull);
        await manager.saveReadHistory(History(
          const HistoryType(6),
          DateTime.fromMillisecondsSinceEpoch(2000),
          '合并中阅读',
          '',
          '',
          2,
          3,
          historyTarget,
          const <int>{1, 2},
          4,
        ));
        final saved = manager.find(historyTarget)!;
        expect(saved.page, 3);
        expect(saved.readEpisode, containsAll(<int>[1, 2]));
        expect(barrier.inFlightCount, 0);
      } finally {
        manager.dispose();
      }

      final started = Completer<void>();
      final release = Completer<void>();
      final inFlight = barrier.runAsyncWrite<String>(
        'in-flight',
        (resolved) async {
          started.complete();
          await release.future;
          return 'inflight-done';
        },
      );
      await started.future;
      expect(barrier.inFlightCount, 1);
      final queuedStarted = Completer<void>();
      barrier.arm('active-lease-prearm');
      final queued = barrier.runAsyncWrite<String>(
        'queued',
        (resolved) async {
          queuedStarted.complete();
          return 'queued:$resolved';
        },
      );
      final acquiring = barrier.acquireMergeWriter();
      await Future<void>.delayed(Duration.zero);
      expect(barrier.isWriterHeld, isFalse);
      expect(barrier.inFlightCount, 1);
      expect(queuedStarted.isCompleted, isFalse);
      release.complete();
      expect(await inFlight, 'inflight-done');
      await acquiring;
      expect(barrier.isWriterHeld, isTrue);
      expect(barrier.inFlightCount, 0);
      await Future<void>.delayed(Duration.zero);
      expect(queuedStarted.isCompleted, isFalse);
      final draining = barrier.releaseAfterCutoverAndDrain();
      expect(await queued, 'queued:queued');
      await draining;
      expect(barrier.isIdle, isTrue);
      expect(barrier.isMergePending, isFalse);
      // release 后 lease 仍在，journal 尚未删：新普通写恢复。
      expect(
        await barrier.runAsyncWrite<String>(
          'post-release',
          (resolved) async => resolved,
        ),
        'post-release',
      );
      await lease.release();
      // active lease 消失但 journal 仍在：旧合并残留 pending 重新拒绝。
      expect(barrier.isMergePending, isTrue);
      await expectLater(
        barrier.runAsyncWrite<String>(
          'stale-pending',
          (resolved) async => resolved,
        ),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      await expectLater(
        barrier.runPreArmOperation(() async => 1),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      await File(store.journalPath).delete();
      expect(barrier.isMergePending, isFalse);
      expect(
        await barrier.runAsyncWrite<String>(
          'after-cleanup',
          (resolved) async => resolved,
        ),
        'after-cleanup',
      );
    });

    test('删除类：mergePending 或 barrier busy 都抛 HistoryWriteBlocked；不含 merge 时放行',
        () async {
      var mergePending = false;
      final barrier = HistoryWriteBarrier(
        aliasRegistry: HistoryTargetAliasRegistry(),
        mergePending: () => mergePending,
      );
      barrier.ensureDeletesAllowed();
      mergePending = true;
      await expectLater(
        Future<void>.sync(barrier.ensureDeletesAllowed),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      mergePending = false;
      barrier.arm('m');
      await expectLater(
        Future<void>.sync(barrier.ensureDeletesAllowed),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      barrier.resetForTest();
      barrier.ensureDeletesAllowed();

      // 默认 provider 实际读 gate 的 journal 状态（不是只看内存 lease）。
      final data = await _newTempDir('history_gate_data');
      final roots = await _newTempDir('history_gate_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      final store = await _writeMergeJournal(
        data.path,
        source: source,
        target: target,
      );
      await PixivLibraryMergeGate.installAtStartup(dataPath: data.path);
      final gateAware = HistoryWriteBarrier(
        aliasRegistry: HistoryTargetAliasRegistry(),
      );
      await expectLater(
        Future<void>.sync(gateAware.ensureDeletesAllowed),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      await expectLater(
        gateAware.runAsyncWrite<String>('target', (target) async => target),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      await expectLater(
        gateAware.runPreArmOperation(() async => 1),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      await File(store.journalPath).delete();
      gateAware.ensureDeletesAllowed();
      expect(
        await gateAware.runAsyncWrite<String>(
          'target',
          (target) async => target,
        ),
        'target',
      );
    });
  });

  group('locations / cutover / residualRoots', () {
    test(
        'cutover 原子写 roots/redirects/residualRoots 并调用 settings；residual 过滤 M1；显式 remember 才除名',
        () async {
      final source = defaultPixivDownloadPath();
      await _newLibrary(source);
      final targetTemp = await _newTempDir('cutover_target');
      final target = p.join(targetTemp.path, 'library');
      final targetLib = await _newLibrary(target);
      final otherRoot = p.join(
        (await _newTempDir('cutover_other')).path,
        'other',
      );
      final sourceAliasKey = p.join(
        (await _newTempDir('cutover_alias')).path,
        'source_alias',
      );
      final chainKey = p.join(
        (await _newTempDir('cutover_chain')).path,
        'chain',
      );
      final unrelatedKey = p.join(
        (await _newTempDir('cutover_redir')).path,
        'unrelated_alias',
      );
      final unrelatedValue = p.join(
        (await _newTempDir('cutover_redir_dest')).path,
        'dest',
      );
      final residualOther = p.join(
        (await _newTempDir('cutover_residual')).path,
        'old',
      );
      final ordinaryRoot = p.join(
        (await _newTempDir('cutover_ordinary')).path,
        'ordinary',
      );
      final locationsFile =
          File(p.join(App.dataPath, 'pixiv_library_locations.json'));
      locationsFile.writeAsStringSync(jsonEncode(<String, Object?>{
        'roots': <String>[source, sourceAliasKey, otherRoot, target],
        'redirects': <String, String>{
          sourceAliasKey: source,
          chainKey: sourceAliasKey,
          unrelatedKey: unrelatedValue,
        },
        'residualRoots': <String>[residualOther],
      }));
      appdata.settings[pixivDownloadDirSettingIndex] = source;
      appdata.settings[22] = ordinaryRoot;

      await PixivLibraryMergeGate.installAtStartup(dataPath: App.dataPath);
      PixivLibraryMergeGate.registerQueueFence(_FakeMergeQueueFence());
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: source,
        to: target,
      );
      try {
        final settingsCalls = <String>[];
        final result = await applyPixivMergeRootCutover(
          lease: lease,
          sourceRoot: source,
          targetRoot: target,
          targetLibraryId: targetLib.folder('root').libraryId,
          applySettings: (value) async {
            // applySettings 必须在 locations 原子写成功之后才被调用。
            final during = jsonDecode(locationsFile.readAsStringSync()) as Map;
            expect(during['roots'], isNot(contains(source)));
            expect(
              (during['residualRoots'] as List).whereType<String>(),
              contains(source),
            );
            settingsCalls.add(value);
            appdata.settings[pixivDownloadDirSettingIndex] = value;
          },
        );
        expect(settingsCalls, <String>[target]);
        expect(result.targetRoot, p.normalize(p.absolute(target)));
        expect(result.roots.any((r) => p.equals(r, source)), isFalse);
        expect(result.roots.any((r) => p.equals(r, sourceAliasKey)), isFalse);
        expect(result.roots.where((r) => p.equals(r, target)).length, 1);
        expect(result.roots.any((r) => p.equals(r, otherRoot)), isTrue);
        // 不新增 from→to redirect；源相关 redirect 删除，其他原样保留。
        expect(result.redirects.containsKey(source), isFalse);
        expect(result.redirects.containsKey(sourceAliasKey), isFalse);
        expect(result.redirects.containsKey(chainKey), isFalse);
        expect(result.redirects[unrelatedKey], unrelatedValue);
        expect(
          result.residualRoots.any((r) => p.equals(r, source)),
          isTrue,
        );
        expect(
          result.residualRoots.any((r) => p.equals(r, residualOther)),
          isTrue,
        );
        expect(isResidualPixivRoot(source), isTrue);
        expect(isResidualPixivRoot(p.join(source, 'folder')), isTrue);
        expect(isResidualPixivRoot(target), isFalse);
        expect(isResidualPixivRoot(residualOther), isTrue);
        expect(
          residualPixivRootsSnapshot().any((r) => p.equals(r, source)),
          isTrue,
        );
        expect(redirectsSnapshot()[unrelatedKey], unrelatedValue);
        expect(resolvePixivLibraryRoot(target), target);
        expect(resolvePixivLibraryRoot(source), source);
        expect(
          pixivLibraryRoots(target).any((r) => p.equals(r, source)),
          isFalse,
        );
        expect(
          pixivLibraryRoots(target).any((r) => p.equals(r, target)),
          isTrue,
        );
        expect(effectivePixivDownloadRoot(), target);
        final relocation = pixivRelocationSourceRoots();
        expect(relocation.any((r) => p.equals(r, source)), isFalse);
        expect(relocation.any((r) => p.equals(r, ordinaryRoot)), isTrue);
      } finally {
        await lease.release();
      }

      // 只有用户显式 remember destination 才把同名 residual 移除。
      rememberPixivLibrary(source);
      expect(isResidualPixivRoot(source), isFalse);
      expect(isResidualPixivRoot(residualOther), isTrue);
      expect(
        residualPixivRootsSnapshot().any((r) => p.equals(r, residualOther)),
        isTrue,
      );
      expect(
        pixivLibraryRoots(target).any((r) => p.equals(r, source)),
        isTrue,
      );
      expect(
        pixivRelocationSourceRoots().any((r) => p.equals(r, source)),
        isTrue,
      );
    });

    test(
        'cutover 锁内拒绝 redirect key、指向目标的别名/重定向、同 libraryId 副本，写前不改 locations/settings',
        () async {
      final roots = await _newTempDir('cutover_deny_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      await _newLibrary(source);
      final targetLib = await _newLibrary(target);
      final targetLibraryId = targetLib.folder('root').libraryId;
      final locationsFile =
          File(p.join(App.dataPath, 'pixiv_library_locations.json'));
      await PixivLibraryMergeGate.installAtStartup(dataPath: App.dataPath);
      PixivLibraryMergeGate.registerQueueFence(_FakeMergeQueueFence());
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: source,
        to: target,
      );
      var settingsCalls = 0;
      try {
        final otherRootParent = await _newTempDir('cutover_deny_other');
        final otherAliasRoot = p.join(otherRootParent.path, 'alias');
        final otherRedirect = p.join(otherRootParent.path, 'redir');
        final sameIdRoot = p.join(otherRootParent.path, 'same_id_library');
        Directory(sameIdRoot).createSync(recursive: true);
        File(targetLib.dbPath).copySync(p.join(sameIdRoot, 'download.db'));
        final cases = <String, Map<String, Object?>>{
          'target_is_redirect_key': <String, Object?>{
            'roots': <String>[source, target],
            'redirects': <String, String>{target: otherAliasRoot},
          },
          'other_root_resolves_to_target': <String, Object?>{
            'roots': <String>[source, otherAliasRoot],
            'redirects': <String, String>{otherAliasRoot: target},
          },
          'other_redirect_value_points_target': <String, Object?>{
            'roots': <String>[source],
            'redirects': <String, String>{otherRedirect: target},
          },
          'other_root_has_same_library_id': <String, Object?>{
            'roots': <String>[source, sameIdRoot],
            'redirects': <String, String>{},
          },
        };
        for (final entry in cases.entries) {
          locationsFile.writeAsStringSync(jsonEncode(<String, Object?>{
            ...entry.value,
            'residualRoots': <String>[],
          }));
          final before = await locationsFile.readAsBytes();
          await expectLater(
            applyPixivMergeRootCutover(
              lease: lease,
              sourceRoot: source,
              targetRoot: target,
              targetLibraryId: targetLibraryId,
              applySettings: (_) async {
                settingsCalls++;
              },
            ),
            throwsA(isA<StateError>()),
            reason: entry.key,
          );
          expect(
            await locationsFile.readAsBytes(),
            before,
            reason: '${entry.key} must not write locations',
          );
          expect(settingsCalls, 0, reason: entry.key);
        }
      } finally {
        await lease.release();
      }
      expect(settingsCalls, 0);
    });

    test('cutover 保留经源根中转的无关 redirect 链，并展开为最终规范值', () async {
      final roots = await _newTempDir('cutover_chain_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      await _newLibrary(source);
      final targetLib = await _newLibrary(target);
      final altDestination = p.join(
        (await _newTempDir('cutover_chain_alt')).path,
        'destination',
      );
      final middle = p.join(
        (await _newTempDir('cutover_chain_middle')).path,
        'middle',
      );
      final alias = p.join(
        (await _newTempDir('cutover_chain_alias')).path,
        'alias',
      );
      final untouchedKey = p.join(
        (await _newTempDir('cutover_chain_untouched')).path,
        'untouched_alias',
      );
      final untouchedFinal = p.join(
        (await _newTempDir('cutover_chain_untouched_final')).path,
        'final',
      );
      final locationsFile =
          File(p.join(App.dataPath, 'pixiv_library_locations.json'));
      locationsFile.writeAsStringSync(jsonEncode(<String, Object?>{
        'roots': <String>[source],
        // source -> altDestination 是旧映射的中转；middle/alias 原本最终解析
        // 到 altDestination（不是本次目标根）。source/middle 因直接命中源而
        // 删除，但无关 alias 必须展开保留，不能留悬空 middle 或静默丢失。
        'redirects': <String, String>{
          source: altDestination,
          middle: source,
          alias: middle,
          untouchedKey: untouchedFinal,
        },
        'residualRoots': <String>[],
      }));
      await PixivLibraryMergeGate.installAtStartup(dataPath: App.dataPath);
      PixivLibraryMergeGate.registerQueueFence(_FakeMergeQueueFence());
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: source,
        to: target,
      );
      try {
        final expectedAlt = p.normalize(p.absolute(altDestination));
        final result = await applyPixivMergeRootCutover(
          lease: lease,
          sourceRoot: source,
          targetRoot: target,
          targetLibraryId: targetLib.folder('root').libraryId,
        );
        expect(result.redirects[alias], expectedAlt);
        expect(result.redirects.containsKey(source), isFalse);
        expect(result.redirects.containsKey(middle), isFalse);
        expect(result.redirects.containsKey(alias), isTrue);
        expect(result.redirects[untouchedKey], untouchedFinal);
        expect(result.roots.any((r) => p.equals(r, source)), isFalse);
        expect(result.roots.any((r) => p.equals(r, target)), isTrue);
        expect(isResidualPixivRoot(source), isTrue);
        expect(redirectsSnapshot()[alias], expectedAlt);
        expect(
          p.normalize(p.absolute(resolvePixivLibraryRoot(alias))),
          expectedAlt,
        );
      } finally {
        await lease.release();
      }
    });

    test('cutover 对经源根中转后最终指向目标根的 redirect 链保守拒绝，不静默删 alias', () async {
      final roots = await _newTempDir('cutover_chain_deny_roots');
      final source = p.join(roots.path, 'source');
      final target = p.join(roots.path, 'target');
      await _newLibrary(source);
      final targetLib = await _newLibrary(target);
      final middle = p.join(
        (await _newTempDir('cutover_chain_deny_middle')).path,
        'middle',
      );
      final alias = p.join(
        (await _newTempDir('cutover_chain_deny_alias')).path,
        'alias',
      );
      final locationsFile =
          File(p.join(App.dataPath, 'pixiv_library_locations.json'));
      locationsFile.writeAsStringSync(jsonEncode(<String, Object?>{
        'roots': <String>[source],
        // alias -> middle -> source -> target：展开后的原始解析目标就是本次
        // 目标根；不能删 alias 了事，也不能写入指向目标的其它 redirect。
        'redirects': <String, String>{
          source: target,
          middle: source,
          alias: middle,
        },
        'residualRoots': <String>[],
      }));
      final before = await locationsFile.readAsBytes();
      await PixivLibraryMergeGate.installAtStartup(dataPath: App.dataPath);
      PixivLibraryMergeGate.registerQueueFence(_FakeMergeQueueFence());
      final lease = await PixivLibraryMergeGate.acquirePixivLibraryMergeLease(
        from: source,
        to: target,
      );
      var settingsCalls = 0;
      try {
        await expectLater(
          applyPixivMergeRootCutover(
            lease: lease,
            sourceRoot: source,
            targetRoot: target,
            targetLibraryId: targetLib.folder('root').libraryId,
            applySettings: (_) async {
              settingsCalls++;
            },
          ),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('指向目标根'),
            ),
          ),
        );
        expect(await locationsFile.readAsBytes(), before);
        expect(settingsCalls, 0);
      } finally {
        await lease.release();
      }
    });
  });
}
