// Pixiv 下载根合并：预检 + 执行（正向完整合并/冲突矩阵/发布安全/停止与恢复入口）。
//
// 全部夹具在系统临时目录；App.dataPath 指向临时目录（App.init dataPathOverride），
// 不触碰真实用户库/设备。本文件为 D 组 execute 测试。

import 'dart:convert';
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart' show Appdata, appdata;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/archive/archive_registry.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart'
    show pixivDownloadDirSettingIndex;
import 'package:picakeep/foundation/pixiv_download_root.dart'
    show effectivePixivDownloadRoot;
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart'
    show redirectsSnapshot, residualPixivRootsSnapshot, resolvePixivLibraryRoot;
import 'package:picakeep/foundation/pixiv_library_merge.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:picakeep/foundation/pixiv_library_merge_history_barrier.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/merge_temp_directory.dart';

class _FakeQueueFence implements PixivLibraryMergeQueueFence {
  final List<PixivLibraryMergeFenceRequest> acquired =
      <PixivLibraryMergeFenceRequest>[];
  final List<PixivLibraryMergeFenceRequest> released =
      <PixivLibraryMergeFenceRequest>[];
  Completer<void>? gate;

  @override
  Future<void> acquirePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request) async {
    acquired.add(request);
    final pending = gate;
    if (pending != null) await pending.future;
  }

  @override
  Future<void> releasePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request) async {
    released.add(request);
  }
}

late Directory _workspace;
int _caseCounter = 0;
late _Case _currentCase;
_FakeQueueFence? _fence;
late ImageDiskQuota _quota;
ImageDiskQuota? _savedQuota;

class _Case {
  _Case(this.root);
  final Directory root;
  int seq = 0;
  PixivLibrary newLibrary(String name) {
    final dir = Directory(p.join(root.path, 'libs', name))..createSync(recursive: true);
    return PixivLibrary(dir.path);
  }
}

void _putRow(
  String folderPath, {
  required String id,
  required String title,
  required String directory,
  String json = '',
  String subtitle = '',
  int time = 1700000000000,
  num size = 0,
}) {
  final db = sqlite3.open(p.join(folderPath, 'download.db'));
  try {
    db.execute(
      'INSERT INTO download(id,title,subtitle,time,directory,size,json) VALUES(?,?,?,?,?,?,?)',
      <Object?>[id, title, subtitle, time, directory, size, json],
    );
  } finally {
    db.dispose();
  }
}

String _pixivJson(String id, {String? name}) {
  final illust = id.startsWith('pixiv') ? id.substring(5) : id;
  return jsonEncode(<String, Object?>{
    'id': id,
    'comicId': illust,
    'name': name ?? '作品 $id',
    'subTitle': '',
    'tags': <String>[],
    'sourceKey': 'pixiv',
    'sourceName': 'pixiv',
    'cover': '',
    'downloadedEps': <int>[],
    'comicSize': 0.0,
  });
}

Uint8List _zipBytes(Map<String, List<int>> files, {DateTime? modified}) {
  final archive = Archive();
  for (final entry in files.entries) {
    archive.addFile(ArchiveFile.bytes(entry.key, entry.value));
  }
  return Uint8List.fromList(
    ZipEncoder().encode(archive,
        level: 6, modified: modified ?? DateTime.utc(2020, 1, 1)),
  );
}

/// 在 folder 内创建一份 Pixiv 作品并登记 download 行。form: dir / zip / image。
Future<String> _addWork(
  PixivFolder folder, {
  required String id,
  required String name,
  required String form,
  String content = 'v1',
  int time = 1700000000000,
  Map<String, List<int>>? files,
}) async {
  final path = p.join(folder.path, name);
  final bytes = utf8.encode('$content-$id');
  switch (form) {
    case 'dir':
      await Directory(path).create(recursive: true);
      final map = files ??
          <String, List<int>>{
            '001.jpg': bytes,
            'cover.jpg': utf8.encode('cover-$content-$id'),
          };
      for (final entry in map.entries) {
        final f = File(p.join(path, entry.key));
        await f.parent.create(recursive: true);
        await f.writeAsBytes(entry.value, flush: true);
      }
      break;
    case 'zip':
      final map = files ?? <String, List<int>>{'001.jpg': bytes};
      await File(path).writeAsBytes(_zipBytes(map), flush: true);
      break;
    case 'image':
      await File(path).writeAsBytes(bytes, flush: true);
      break;
    default:
      throw ArgumentError('unknown form $form');
  }
  _putRow(folder.path,
      id: id,
      title: '作品$id',
      directory: name,
      json: _pixivJson(id, name: '作品$id'),
      size: bytes.length,
      time: time);
  return path;
}

String _treeDigest(String root) {
  final entries = <String>[];
  void walk(Directory dir) {
    final list = dir.listSync(followLinks: false)
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final entity in list) {
      final rel = p.relative(entity.path, from: root);
      if (entity is File) {
        entries.add('F|$rel|${entity.lengthSync()}|${sha256.convert(entity.readAsBytesSync())}');
      } else if (entity is Directory) {
        entries.add('D|$rel');
        walk(entity);
      } else if (entity is Link) {
        entries.add('L|$rel');
      }
    }
  }

  final dir = Directory(root);
  if (dir.existsSync()) walk(dir);
  return sha256.convert(utf8.encode(entries.join('\n'))).toString();
}

PixivLibraryMergeOptions _options({
  PixivLibraryMergeCoverRegistrar? cover,
  bool persistSettings = false,
}) {
  return PixivLibraryMergeOptions(
    historyDataRoots: <String>[App.dataPath],
    appVersion: 'test',
    downloadTasks: const <PixivLibraryMergeTaskSnapshot>[],
    downloadMigrationLocked: false,
    migrationTaskRunning: false,
    spaceProbe: (_) async => 1 << 40,
    applySettings: persistSettings
        ? null
        : (target) async {
            appdata.settings[pixivDownloadDirSettingIndex] = target;
          },
    coverRegistrar: cover,
  );
}

Future<void> _resetState() async {
  try {
    await _quota.drain();
  } catch (_) {}
  try {
    await (await CoverLifecycleStore.forCurrentRoot()).close();
  } catch (_) {}
  final controller = MigrationTaskController.instance;
  if (controller.isRunning) {
    controller.finish(controller.current!.id, completed: false);
  }
  PixivLibraryMergeGate.resetForTest();
  HistoryWriteBarrier.instance.resetForTest();
  HistoryTargetAliasRegistry.instance.resetForTest();
  debugPixivLibraryMergeStageHook = null;
  appdata.settings[pixivDownloadDirSettingIndex] = '';
  appdata.settings[22] = '';
  PixivLibrary.hasPendingDownloads = null;
  PixivLibrary.rootWriteBlocked = null;
  PixivLibrary.pixivLibraryMergeWriteGuard = null;
  PixivLibrary.pixivLibraryMergeOwnerValidator = null;
  for (final rel in <String>[
    'pixiv_library_locations.json',
    'pixiv_root_move.json',
    'local_trash.db',
  ]) {
    for (final suffix in <String>['', '-wal', '-shm', '-journal']) {
      final f = File(p.join(App.dataPath, '$rel$suffix'));
      try {
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }
  for (final rel in <String>['pixiv_library_merge', 'cover_lifecycle']) {
    final dir = Directory(p.join(App.dataPath, rel));
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } catch (_) {}
  }
  PixivLibraryMergeGate.installTestAllowGuard();
}

Future<void> _installStartup() async {
  await PixivLibraryMergeGate.installAtStartup(dataPath: App.dataPath);
  _fence = _FakeQueueFence();
  PixivLibraryMergeGate.registerQueueFence(_fence);
}

class _Fixture {
  _Fixture({
    required this.source,
    required this.target,
    required this.sourceRootFolder,
    required this.targetRootFolder,
    required this.sourceFolderA,
    required this.targetFolderB,
    required this.sourceDuplicateFolder,
    required this.movedRootDirPath,
    required this.movedRootImagePath,
    required this.movedArchivePath,
  });

  final PixivLibrary source;
  final PixivLibrary target;
  final PixivFolder sourceRootFolder;
  final PixivFolder targetRootFolder;
  final PixivFolder sourceFolderA;
  final PixivFolder targetFolderB;
  final PixivFolder sourceDuplicateFolder;
  final String movedRootDirPath;
  final String movedRootImagePath;
  final String movedArchivePath;
}

/// 标准夹具：
/// 源 root：目录 pixiv3001、单图 pixiv3002；
/// 源 "分组 A"：zip pixiv3003（move）、目录 pixiv3004（目标已有同内容 →
/// duplicate，位于目标“已有分组”）、目录 pixiv3005（目标 root 同 ID 内容不同 →
/// conflict）；
/// 源另有“仅冲突夹”（只放同 ID 冲突项）不应建空目标夹；源有非 Pixiv 行/未知项。
/// 目标 root：已有作品、同 ID 异内容、非 Pixiv 行、未知文件、.nomedia。
Future<_Fixture> _buildStandardFixture() async {
  final source = _currentCase.newLibrary('source');
  final target = _currentCase.newLibrary('target');
  await source.initialize();
  await target.initialize();
  final sourceRootFolder = source.folder('root');
  final targetRootFolder = target.folder('root');

  // 目标既有分组与一个重复作品（pixiv3004）。
  final targetFolderB = await target.createFolder('已有分组');
  final sourceFolderA = await source.createFolder('分组 A');
  final sourceOnlyConflictFolder = await source.createFolder('仅冲突夹');

  // 目标 root：既有普通作品（保持不动）。
  await _addWork(targetRootFolder,
      id: 'pixiv2001', name: '既有目录作品', form: 'dir', content: 'target-existing');
  // 目标 root 已有与源 3005 同 ID、内容不同的目录。
  await _addWork(targetRootFolder,
      id: 'pixiv3005', name: '目标版本3005', form: 'dir', content: 'target-3005');
  await _addWork(targetRootFolder,
      id: 'pixiv3006', name: '目标版本3006', form: 'dir', content: 'target-3006');
  // 目标 "已有分组" 已有与源 3004 同 ID 同内容的目录。
  await _addWork(targetFolderB,
      id: 'pixiv3004', name: '目标已有3004', form: 'dir', content: 'same-3004');

  // 目标非 Pixiv 行 + 未知文件。
  final targetOtherDir = p.join(targetFolderB.path, '其它来源目录');
  await Directory(targetOtherDir).create(recursive: true);
  await File(p.join(targetOtherDir, 'a.txt')).writeAsString('other-source', flush: true);
  _putRow(targetFolderB.path,
      id: 'local-other-1',
      title: '其它来源条目',
      directory: '其它来源目录',
      json: jsonEncode(<String, Object?>{'id': 'local-other-1', 'name': '其它来源条目'}));
  await File(p.join(target.root, '未知顶层文件.bin')).writeAsBytes(<int>[1, 2, 3], flush: true);
  await File(p.join(target.root, '.nomedia')).writeAsString('', flush: true);

  // 源 root：move 目录、move 单图、非 Pixiv 行、未知文件、.nomedia。
  final movedRootDirPath = await _addWork(sourceRootFolder,
      id: 'pixiv3001', name: '源根目录作品', form: 'dir', content: 'src-3001');
  final movedRootImagePath = await _addWork(sourceRootFolder,
      id: 'pixiv3002', name: '源根单图.jpg', form: 'image', content: 'src-3002');
  await File(p.join(source.root, '源未知.txt')).writeAsString('keep-me', flush: true);
  await File(p.join(source.root, '.nomedia')).writeAsString('', flush: true);
  final sourceOtherDir = p.join(source.root, '源其它目录');
  await Directory(sourceOtherDir).create(recursive: true);
  await File(p.join(sourceOtherDir, 'note.txt')).writeAsString('non-pixiv', flush: true);
  _putRow(source.root,
      id: 'other-src-1',
      title: '源非 Pixiv',
      directory: '源其它目录',
      json: jsonEncode(<String, Object?>{'id': 'other-src-1', 'name': '源非 Pixiv'}));

  // 源 "分组 A"：move zip、duplicate 目录、conflict 目录。
  final movedArchivePath = await _addWork(sourceFolderA,
      id: 'pixiv3003',
      name: '分组归档.zip',
      form: 'zip',
      content: 'src-3003',
      files: <String, List<int>>{
        '001.jpg': utf8.encode('src-3003-001'),
        '002.jpg': utf8.encode('src-3003-002'),
      });
  await _addWork(sourceFolderA,
      id: 'pixiv3004', name: '源重复3004', form: 'dir', content: 'same-3004');
  await _addWork(sourceFolderA,
      id: 'pixiv3005', name: '源冲突3005', form: 'dir', content: 'src-3005');
  // 源 "仅冲突夹"：pixiv3006 目标同 ID 异内容 → conflict；只有冲突不建空夹。
  await _addWork(sourceOnlyConflictFolder,
      id: 'pixiv3006', name: '仅冲突副本', form: 'dir', content: 'src-3006');

  appdata.settings[pixivDownloadDirSettingIndex] = source.root;
  // 普通下载根不与测试根重叠（settings[22] 空 = <App.dataPath>/download）。
  return _Fixture(
    source: source,
    target: target,
    sourceRootFolder: sourceRootFolder,
    targetRootFolder: targetRootFolder,
    sourceFolderA: sourceFolderA,
    targetFolderB: targetFolderB,
    sourceDuplicateFolder: sourceOnlyConflictFolder,
    movedRootDirPath: movedRootDirPath,
    movedRootImagePath: movedRootImagePath,
    movedArchivePath: movedArchivePath,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
      );
    }
    _workspace = await createMergeTempDirectory('pk_merge_d_execute_');
    _savedQuota = ImageDiskQuota.overrideForTesting;
    _quota = ImageDiskQuota(
      roots: () => <String>[
        App.cachePath,
        p.join(App.dataPath, 'local_library_cache', 'covers'),
        p.join(App.dataPath, 'cover_lifecycle', 'files'),
      ],
      idleLimitBytes: () => 500 << 20,
      space: (_) async => const ImageDiskSpace(16 << 30, 'fixture-volume'),
    );
    ImageDiskQuota.overrideForTesting = _quota;
    ArchiveRegistry.initDefaults();
    await App.init(
      dataPathOverride: p.join(_workspace.path, 'app'),
      cachePathOverride: p.join(_workspace.path, 'cache'),
    );
  });

  setUp(() async {
    await _resetState();
    _caseCounter++;
    final dir = Directory(p.join(_workspace.path, 'case_$_caseCounter'))
      ..createSync(recursive: true);
    _currentCase = _Case(dir);
    _fence = null;
  });

  tearDown(() async {
    debugPixivLibraryMergeStageHook = null;
    try {
      await (await CoverLifecycleStore.forCurrentRoot()).close();
    } catch (_) {}
    PixivLibraryMergeGate.resetForTest();
    HistoryWriteBarrier.instance.resetForTest();
    HistoryTargetAliasRegistry.instance.resetForTest();
    final controller = MigrationTaskController.instance;
    if (controller.isRunning) controller.finish(controller.current!.id, completed: false);
  });

  tearDownAll(() async {
    try {
      await (await CoverLifecycleStore.forCurrentRoot()).close();
    } catch (_) {}
    try {
      await _workspace.delete(recursive: true);
    } catch (_) {}
    ImageDiskQuota.overrideForTesting = _savedQuota;
  });

  test('默认切根写入失败时保留源根和写屏障，显式恢复后持久化目标根', () async {
    final saved = appdata;
    SharedPreferences.setMockInitialValues({});
    SettingsCommitCoordinator.debugResetAllPathState();
    appdata = Appdata();
    addTearDown(() {
      appdata = saved;
      SettingsCommitCoordinator.debugResetAllPathState();
    });
    appdata.settings[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
    final fx = await _buildStandardFixture();
    final prefs = await SharedPreferences.getInstance();
    final disk = File(p.join(App.dataPath, 'settings'));
    expect(p.isWithin(_workspace.path, disk.path), isTrue);
    await disk.writeAsString(jsonEncode(appdata.settings), flush: true);
    addTearDown(() async {
      if (await disk.exists()) await disk.delete();
    });
    await appdata.readSettings(prefs);
    await _installStartup();
    final options = _options(persistSettings: true);
    final pre = await preflightPixivLibraryMerge(
      from: fx.source.root,
      to: fx.target.root,
      options: options,
    );
    expect(pre.blockers, isEmpty);
    // 用同名目录阻止原子替换，跨平台生效，也不依赖当前进程权限。
    final backup = await disk.rename(p.join(_workspace.path, 'saved-settings'));
    final blocker = await Directory(disk.path).create();
    try {
      final result = await startPixivLibraryMerge(
        from: fx.source.root,
        to: fx.target.root,
        expectedFingerprint: pre.fingerprint,
        options: options,
      );
      expect(result.success, isFalse);
      expect(result.error, contains('切根'));
      expect(hasPendingPixivLibraryMerge(options: options), isTrue);
      expect(() => PixivLibraryMergeGate.ensureNoMergeInProgress(),
          throwsA(isA<PixivLibraryMergeBlocked>()));
      expect(appdata.settings[pixivDownloadDirSettingIndex], fx.source.root);
      expect(effectivePixivDownloadRoot(), fx.source.root);
    } finally {
      await blocker.delete();
      await backup.rename(disk.path);
    }
    expect(effectivePixivDownloadRoot(), fx.source.root);
    final resumed = await resumePixivLibraryMerge(options: options);
    expect(resumed.success, isTrue, reason: resumed.error);
    expect(hasPendingPixivLibraryMerge(options: options), isFalse);
    expect(effectivePixivDownloadRoot(), fx.target.root);
    expect(jsonDecode(await disk.readAsString())[pixivDownloadDirSettingIndex],
        fx.target.root);
    final restarted = Appdata();
    await restarted.readSettings(prefs);
    expect(restarted.settings[pixivDownloadDirSettingIndex], fx.target.root);
    expect(residualPixivRootsSnapshot(), contains(fx.source.root));
  });

  test('下载目录有一次保存失败留下的 pending 时，同进程合并切根仍成功并丢弃旧 pending',
      () async {
    final saved = appdata;
    SharedPreferences.setMockInitialValues({});
    SettingsCommitCoordinator.debugResetAllPathState();
    appdata = Appdata();
    addTearDown(() {
      appdata = saved;
      SettingsCommitCoordinator.debugResetAllPathState();
    });
    appdata.settings[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
    final fx = await _buildStandardFixture();
    final prefs = await SharedPreferences.getInstance();
    final disk = File(p.join(App.dataPath, 'settings'));
    await disk.writeAsString(jsonEncode(appdata.settings), flush: true);
    await appdata.readSettings(prefs);
    await _installStartup();
    final options = _options(persistSettings: true);

    // 模拟：用户在设置页把 Pixiv 下载目录改成一个新值，但保存失败（写盘前抛错）。
    // 回滚成功，live 与 pendingSnapshotDelta 保留用户这次改动，磁盘仍是源根。
    final stale = p.join(_workspace.path, 'stale-pixiv-edit');
    var failNext = true;
    final faulty = SettingsCommitCoordinator(
      settingsPath: () => '${App.dataPath}/settings',
      readLiveSettings: () => appdata.settings,
      defaultsProvider: () => Appdata.defaultSettingsValues,
      onStage: (stage) {
        if (failNext && stage == SettingsCommitStage.beforeDiskReplace) {
          failNext = false;
          throw StateError('fixture: 设置保存失败（写盘前）');
        }
      },
    );
    appdata.settings[pixivDownloadDirSettingIndex] = stale;
    final delta = faulty.captureSnapshotDelta();
    expect(delta[pixivDownloadDirSettingIndex], stale);
    await expectLater(
      faulty.commitCapturedSnapshot(delta),
      throwsA(isA<SettingsCommitException>()),
    );
    expect(appdata.settings[pixivDownloadDirSettingIndex], stale);
    expect(jsonDecode(await disk.readAsString())[pixivDownloadDirSettingIndex],
        fx.source.root);
    // 保存失败后界面把显示值回滚回原值（live 回到源根），但 pending 里仍留着
    // 用户那次未落盘的编辑——这正是进入合并前的状态。
    appdata.settings[pixivDownloadDirSettingIndex] = fx.source.root;

    final pre = await preflightPixivLibraryMerge(
      from: fx.source.root,
      to: fx.target.root,
      options: options,
    );
    expect(pre.blockers, isEmpty);
    final result = await startPixivLibraryMerge(
      from: fx.source.root,
      to: fx.target.root,
      expectedFingerprint: pre.fingerprint,
      options: options,
    );
    expect(result.success, isTrue, reason: result.error);
    expect(appdata.settings[pixivDownloadDirSettingIndex], fx.target.root);
    expect(effectivePixivDownloadRoot(), fx.target.root);
    expect(jsonDecode(await disk.readAsString())[pixivDownloadDirSettingIndex],
        fx.target.root);
    expect(hasPendingPixivLibraryMerge(options: options), isFalse);

    // 旧 pending 值已被丢弃：后续一次普通设置保存不能把源根前的旧编辑写回磁盘。
    await appdata.updateSettings();
    expect(jsonDecode(await disk.readAsString())[pixivDownloadDirSettingIndex],
        fx.target.root);
    expect(appdata.settings[pixivDownloadDirSettingIndex], fx.target.root);
  });

  test('预检只读 + 正向完整合并：目录/zip/单图、新文件夹、重复/冲突保留、切根/报告', () async {
    final fx = await _buildStandardFixture();
    await _installStartup();
    final sourceBefore = _treeDigest(fx.source.root);
    final targetBefore = _treeDigest(fx.target.root);
    final settingsBefore = appdata.settings[pixivDownloadDirSettingIndex];

    final pre = await preflightPixivLibraryMerge(
      from: fx.source.root,
      to: fx.target.root,
      options: _options(),
    );
    expect(pre.blockers, isEmpty, reason: pre.blockers.map((b) => '${b.code}: ${b.message}').join('\n'));
    final plan = pre.plan;
    expect(plan.summary.movedCount, 3);
    expect(plan.summary.duplicateCount, 1);
    expect(plan.summary.conflictCount, 2);
    expect(plan.summary.totalCount, 6);
    expect(plan.summary.moveBytes, greaterThan(0));
    expect(
      plan.summary.estimatedRequired,
      plan.summary.moveBytes + pixivMergeSafetyMarginBytes(plan.summary.moveBytes),
    );
    expect(plan.fingerprint, isNotEmpty);

    // 只读：不写盘、不建目标夹/journal、不切设置。
    expect(_treeDigest(fx.source.root), sourceBefore);
    expect(_treeDigest(fx.target.root), targetBefore);
    expect(File(p.join(App.dataPath, 'pixiv_library_merge', 'journal.json')).existsSync(), isFalse);
    expect(Directory(p.join(fx.target.root, '分组 A（合并）')).existsSync(), isFalse);
    expect(appdata.settings[pixivDownloadDirSettingIndex], settingsBefore);
    expect(readPixivLibraryMergeReports(options: _options()), isEmpty);
    expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);

    // 指纹稳定（再次预检 UUID 不同但指纹相同）。
    final pre2 = await preflightPixivLibraryMerge(
      from: fx.source.root,
      to: fx.target.root,
      options: _options(),
    );
    expect(pre2.fingerprint, pre.fingerprint);

    final byWork = <String, MergeItemPlan>{
      for (final item in plan.items) item.itemKey: item,
    };
    MergeItemPlan itemOfFolder(String folderId, String id) =>
        byWork['$folderId|$id']!;
    final rootDirItem = itemOfFolder('root', 'pixiv3001');
    final rootImageItem = itemOfFolder('root', 'pixiv3002');
    final zipItem = itemOfFolder(fx.sourceFolderA.id, 'pixiv3003');
    final dupItem = itemOfFolder(fx.sourceFolderA.id, 'pixiv3004');
    final conflictItem = itemOfFolder(fx.sourceFolderA.id, 'pixiv3005');
    expect(rootDirItem.state, MergeItemState.move);
    expect(rootImageItem.state, MergeItemState.move);
    expect(zipItem.state, MergeItemState.move);
    expect(zipItem.form, PixivForm.zip);
    expect(rootDirItem.form, PixivForm.directory);
    expect(rootImageItem.form, PixivForm.singleImage);
    expect(dupItem.state, MergeItemState.duplicate);
    expect(dupItem.reason, MergeReasonCode.duplicateInTarget.wire);
    expect(conflictItem.state, MergeItemState.conflict);
    expect(conflictItem.reason, MergeReasonCode.targetSameIdDifferentContent.wire);
    expect(conflictItem.targetPath, contains('目标版本3005'));

    // 文件夹映射：root→root；只有含 move 的 "分组 A" 建新夹；名确定。
    final rootMap = plan.folders.firstWhere((f) => f.sourceFolderId == 'root');
    expect(rootMap.isNew, isFalse);
    expect(rootMap.targetFolderId, 'root');
    expect(rootMap.targetPath, '.');
    final newFolder = plan.folders.firstWhere((f) => f.sourceFolderId == fx.sourceFolderA.id);
    expect(newFolder.isNew, isTrue);
    expect(newFolder.targetName, '分组 A（合并）');
    expect(newFolder.targetPath, '分组 A（合并）');
    expect(newFolder.moveItemCount, 1);
    expect(newFolder.state, MergeFolderState.planned);
    expect(newFolder.targetPosition, 2); // 目标现有 root(0) / 已有分组(1) → append 2
    expect(plan.folders.any((f) => f.sourceFolderId == fx.sourceDuplicateFolder.id), isFalse);
    expect(rootDirItem.targetPath, p.join(fx.target.root, '源根目录作品'));
    expect(zipItem.targetPath, p.join(fx.target.root, '分组 A（合并）', '分组归档.zip'));
    expect(dupItem.targetPath, p.join(fx.targetFolderB.path, '目标已有3004'));

    // 历史映射：move×3 + duplicate×1。
    expect(plan.historyMappings, hasLength(4));
    expect(plan.historyMappings.where((m) => m.isDuplicate), hasLength(1));
    expect(
      plan.historyMappings.every((m) => m.oldTarget.startsWith('local_download::pixiv_folder::')),
      isTrue,
    );

    // retainedItems 逐项：源/目标非 Pixiv 行、未知项、重复、冲突都有具体路径。
    List<MergeRetainedItem> findRetained(MergeRetainedKind kind,
            {MergeSide? side, String? pathPart}) =>
        plan.retainedItems
            .where((r) =>
                r.kind == kind &&
                (side == null || r.side == side) &&
                (pathPart == null || (r.sourcePath ?? r.targetPath ?? '').contains(pathPart)))
            .toList();
    final srcNonPixiv = findRetained(MergeRetainedKind.nonPixivRow,
        side: MergeSide.source, pathPart: '源其它目录');
    expect(srcNonPixiv, hasLength(1));
    expect(srcNonPixiv.single.rowId, 'other-src-1');
    expect(srcNonPixiv.single.sourceExists, isTrue);
    expect(findRetained(MergeRetainedKind.unknownEntry,
        side: MergeSide.source, pathPart: '源未知.txt'), hasLength(1));
    final tgtNonPixiv = findRetained(MergeRetainedKind.nonPixivRow,
        side: MergeSide.target, pathPart: '其它来源目录');
    expect(tgtNonPixiv, hasLength(1));
    expect(tgtNonPixiv.single.rowId, 'local-other-1');
    expect(findRetained(MergeRetainedKind.unknownEntry,
        side: MergeSide.target, pathPart: '未知顶层文件.bin'), hasLength(1));
    expect(findRetained(MergeRetainedKind.duplicate, side: MergeSide.source), hasLength(1));
    expect(findRetained(MergeRetainedKind.conflict, side: MergeSide.source), hasLength(2));
    // 已引用作品目录内部文件不误报为 unknown。
    expect(findRetained(MergeRetainedKind.unknownEntry, pathPart: '001.jpg'), isEmpty);
    // 管理文件排除：.nomedia / download.db 等不在 retainedItems。
    expect(findRetained(MergeRetainedKind.unknownEntry, pathPart: '.nomedia'), isEmpty);
    expect(findRetained(MergeRetainedKind.unknownEntry, pathPart: 'download.db'), isEmpty);
    final retainedKeys = plan.retainedItems.map((r) => r.retainedKey).toSet();
    expect(retainedKeys.length, plan.retainedItems.length);
    expect(plan.retainedCounts.sourceTotal, greaterThanOrEqualTo(5));

    // ---- 执行 ----
    final result = await startPixivLibraryMerge(
      from: fx.source.root,
      to: fx.target.root,
      expectedFingerprint: pre.fingerprint,
      options: _options(),
    );
    expect(result.success, isTrue, reason: result.error);
    final report = result.report!;
    expect(report.phase, MergePhase.completed);
    expect(report.partial, isFalse);
    expect(report.summary.movedCount, 3);
    expect(report.summary.duplicateCount, 1);
    expect(report.summary.conflictCount, 2);
    expect(report.summary.failedCount, 0);
    expect(report.currentRoot, p.normalize(fx.target.root));
    expect(result.mergeId, isNotNull);

    // 目标 move 项：实体/行/封面。
    final newTargetFolder = p.join(fx.target.root, '分组 A（合并）');
    final movedDirTarget = p.join(fx.target.root, '源根目录作品');
    final movedImageTarget = p.join(fx.target.root, '源根单图.jpg');
    final movedZipTarget = p.join(newTargetFolder, '分组归档.zip');
    expect(File(p.join(movedDirTarget, '001.jpg')).existsSync(), isTrue);
    expect(File(movedImageTarget).existsSync(), isTrue);
    expect(File(movedZipTarget).existsSync(), isTrue);
    // zip 是原件字节复制。
    expect(sha256.convert(File(movedZipTarget).readAsBytesSync()),
        sha256.convert(_zipBytes(<String, List<int>>{
          '001.jpg': utf8.encode('src-3003-001'),
          '002.jpg': utf8.encode('src-3003-002'),
        })));

    // 目标行字段：directory=目标相对名、json 原样；同 ID 不重复。
    List<Map<String, Object?>> rowsOf(String folderPath) {
      final db = sqlite3.open(p.join(folderPath, 'download.db'), mode: OpenMode.readOnly);
      try {
        return <Map<String, Object?>>[
          for (final row in db.select('SELECT * FROM download'))
            Map<String, Object?>.from(row),
        ];
      } finally {
        db.dispose();
      }
    }

    final targetRootRows = rowsOf(fx.target.root);
    final targetNewFolderRows = rowsOf(newTargetFolder);
    final targetDirRow = targetRootRows.singleWhere((r) => r['id'] == 'pixiv3001');
    expect(targetDirRow['directory'], '源根目录作品');
    expect(targetDirRow['json'], _pixivJson('pixiv3001', name: '作品pixiv3001'));
    expect(targetDirRow['title'], '作品pixiv3001');
    expect(targetRootRows.where((r) => r['id'] == 'pixiv3001'), hasLength(1));
    expect(targetRootRows.where((r) => r['id'] == 'pixiv3002'), hasLength(1));
    expect(targetRootRows.where((r) => r['id'] == 'pixiv3005'), hasLength(1));
    expect(targetRootRows.singleWhere((r) => r['id'] == 'pixiv3005')['directory'], '目标版本3005');
    expect(targetNewFolderRows.where((r) => r['id'] == 'pixiv3003'), hasLength(1));
    expect(targetNewFolderRows.singleWhere((r) => r['id'] == 'pixiv3003')['directory'], '分组归档.zip');
    expect(targetNewFolderRows.any((r) => r['id'] == 'pixiv3004' || r['id'] == 'pixiv3005'), isFalse);

    // 目标新文件夹 identity/排序/默认不变。
    final targetFoldersAfter = fx.target.folders(counts: true);
    final created = targetFoldersAfter.singleWhere((f) => f.name == '分组 A（合并）');
    expect(created.libraryId, targetFoldersAfter.first.libraryId);
    expect(created.relativePath, '分组 A（合并）');
    expect(created.isDefault, isFalse);
    expect(created.count, 1);
    final createdDb = sqlite3.open(p.join(created.path, 'download.db'), mode: OpenMode.readOnly);
    try {
      final identity = createdDb.select('SELECT * FROM pixiv_folder_identity');
      expect(identity, hasLength(1));
      expect(identity.single['library_id'], targetFoldersAfter.first.libraryId);
      expect(identity.single['folder_id'], created.id);
    } finally {
      createdDb.dispose();
    }
    final rootFolderAfter = targetFoldersAfter.singleWhere((f) => f.id == 'root');
    expect(rootFolderAfter.isDefault, isTrue);
    final oldGroup = targetFoldersAfter.singleWhere((f) => f.id == fx.targetFolderB.id);
    expect(oldGroup.name, '已有分组'); // 既有排序/名称不变
    expect(targetFoldersAfter.last.id, created.id); // append

    // 重复/冲突源项保留；目标既有不变。
    expect(Directory(fx.movedRootDirPath).existsSync(), isFalse);
    expect(File(fx.movedRootImagePath).existsSync(), isFalse);
    expect(File(fx.movedArchivePath).existsSync(), isFalse);
    expect(File(p.join(fx.sourceFolderA.path, '源重复3004', '001.jpg')).existsSync(), isTrue);
    expect(File(p.join(fx.sourceFolderA.path, '源冲突3005', '001.jpg')).existsSync(), isTrue);
    final sourceRootRows = rowsOf(fx.source.root);
    expect(sourceRootRows.where((r) => r['id'] == 'pixiv3001'), isEmpty);
    expect(sourceRootRows.where((r) => r['id'] == 'pixiv3002'), isEmpty);
    expect(sourceRootRows.where((r) => r['id'] == 'other-src-1'), hasLength(1));
    final sourceARows = rowsOf(fx.sourceFolderA.path);
    expect(sourceARows.where((r) => r['id'] == 'pixiv3003'), isEmpty);
    expect(sourceARows.where((r) => r['id'] == 'pixiv3004'), hasLength(1));
    expect(sourceARows.where((r) => r['id'] == 'pixiv3005'), hasLength(1));
    expect(rowsOf(fx.sourceDuplicateFolder.path).where((r) => r['id'] == 'pixiv3006'), hasLength(1));
    expect(File(p.join(fx.target.root, '未知顶层文件.bin')).existsSync(), isTrue);
    expect(File(p.join(fx.targetFolderB.path, '其它来源目录', 'a.txt')).existsSync(), isTrue);
    expect(File(p.join(fx.source.root, '源未知.txt')).existsSync(), isTrue);
    expect(File(p.join(fx.source.root, '.nomedia')).existsSync(), isTrue);
    expect(File(p.join(fx.sourceFolderA.path, 'download.db')).existsSync(), isTrue);

    // 封面严格登记并读回（目标 path，identity = pixiv comicId）。
    final downloadedDir = parseDownloadedItemRecordJson(
      'pixiv3001',
      _pixivJson('pixiv3001', name: '作品pixiv3001'),
      directory: '源根目录作品',
    )!;
    final identity = downloadedCoverIdentity(downloadedDir)!;
    expect(isLocalCoverSourceRegistered(identity, movedDirTarget), isTrue);
    final downloadedZip = parseDownloadedItemRecordJson(
      'pixiv3003',
      _pixivJson('pixiv3003', name: '作品pixiv3003'),
      directory: '分组归档.zip',
    )!;
    expect(isLocalCoverSourceRegistered(downloadedCoverIdentity(downloadedZip)!, movedZipTarget), isTrue);

    // 切根：locations/settings/effective root/residual。
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(fx.target.root));
    expect(p.equals(effectivePixivDownloadRoot(), fx.target.root), isTrue);
    expect(residualPixivRootsSnapshot().any((r) => p.equals(r, fx.source.root)), isTrue);
    expect(redirectsSnapshot().containsKey(p.normalize(fx.source.root)), isFalse);
    expect(resolvePixivLibraryRoot(fx.target.root), p.normalize(fx.target.root));
    final rootsSnapshot = jsonDecode(
      File(p.join(App.dataPath, 'pixiv_library_locations.json')).readAsStringSync(),
    ) as Map;
    final rootsList = (rootsSnapshot['roots'] as List).cast<String>();
    expect(rootsList.any((r) => p.equals(r, fx.source.root)), isFalse);
    expect(rootsList.any((r) => p.equals(r, fx.target.root)), isTrue);

    // 持久报告/归档/无 pending journal。
    expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    final reports = readPixivLibraryMergeReports(options: _options());
    expect(reports, hasLength(1));
    expect(reports.single.isValid, isTrue);
    expect(reports.single.mergeId, result.mergeId);
    expect(reports.single.report!.retainedItems.any((r) => r.kind == MergeRetainedKind.conflict), isTrue);
    expect(reports.single.report!.retainedItems.any((r) => r.kind == MergeRetainedKind.duplicate), isTrue);
    expect(reports.single.report!.retainedItems.any((r) => r.pathText.contains('源未知.txt')), isTrue);
    expect(reports.single.report!.ownedResidualPaths, isEmpty);
    final store = MergeJournalStore.forDataPath(App.dataPath);
    expect(File(store.archiveJournalPathFor(result.mergeId!)).existsSync(), isTrue);
    expect(File(store.reportPathFor(result.mergeId!)).existsSync(), isTrue);
    expect(MigrationTaskController.instance.isRunning, isFalse);
    expect(MigrationTaskController.instance.progress?.stage, 'done');

    // 栅栏 acquire/release 各一次，且没有 pause/队列写。
    expect(_fence!.acquired, hasLength(1));
    expect(_fence!.released, hasLength(1));
  });

  test('仅重复/冲突（0 move）也能完成：不建空夹、切根成功、报告计数', () async {
    final source = _currentCase.newLibrary('onlydup_source');
    final target = _currentCase.newLibrary('onlydup_target');
    await source.initialize();
    await target.initialize();
    final sourceFolder = await source.createFolder('重复冲突夹');
    await _addWork(source.folder('root'),
        id: 'pixiv4001', name: 'dupSource', form: 'dir', content: 'same');
    await _addWork(target.folder('root'),
        id: 'pixiv4001', name: 'dupTarget', form: 'dir', content: 'same');
    await _addWork(sourceFolder,
        id: 'pixiv4002', name: 'conflictSrc', form: 'dir', content: 'src');
    await _addWork(target.folder('root'),
        id: 'pixiv4002', name: 'conflictTgt', form: 'dir', content: 'tgt');
    appdata.settings[pixivDownloadDirSettingIndex] = source.root;
    await _installStartup();

    final pre = await preflightPixivLibraryMerge(
      from: source.root,
      to: target.root,
      options: _options(),
    );
    expect(pre.blockers, isEmpty);
    expect(pre.summary.movedCount, 0);
    expect(pre.summary.duplicateCount, 1);
    expect(pre.summary.conflictCount, 1);
    expect(pre.folders, hasLength(1)); // 仅 root 映射，无空目标夹。
    expect(_treeDigest(target.root), isNotEmpty);

    final targetRowsBefore = _treeDigest(target.root);
    final result = await startPixivLibraryMerge(
      from: source.root,
      to: target.root,
      expectedFingerprint: pre.fingerprint,
      options: _options(),
    );
    expect(result.success, isTrue, reason: result.error);
    final report = result.report!;
    expect(report.summary.movedCount, 0);
    expect(report.summary.duplicateCount, 1);
    expect(report.summary.conflictCount, 1);
    expect(report.partial, isFalse);
    expect(report.currentRoot, p.normalize(target.root));
    expect(Directory(p.join(target.root, '重复冲突夹（合并）')).existsSync(), isFalse);
    // 目标无新增行/目标既有字节不变（仅切根文件不在根内）。
    expect(_treeDigest(target.root), targetRowsBefore);
    // 源重复/冲突原路径与行完整保留。
    expect(File(p.join(source.root, 'dupSource', '001.jpg')).existsSync(), isTrue);
    expect(File(p.join(sourceFolder.path, 'conflictSrc', '001.jpg')).existsSync(), isTrue);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(target.root));
    expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    expect(report.history.aliasMappings, isNotEmpty); // duplicate old→new 镜像
    expect(report.retainedItems.any((r) => r.kind == MergeRetainedKind.duplicate), isTrue);
    expect(report.retainedItems.any((r) => r.kind == MergeRetainedKind.conflict), isTrue);
  });

  test('单条 copy 失败记 failed 且继续其他项；不切根；恢复后完成', () async {
    final source = _currentCase.newLibrary('copyfail_source');
    final target = _currentCase.newLibrary('copyfail_target');
    await source.initialize();
    await target.initialize();
    await _addWork(source.folder('root'),
        id: 'pixiv5001', name: 'one', form: 'dir', content: 'a');
    await _addWork(source.folder('root'),
        id: 'pixiv5002', name: 'two', form: 'dir', content: 'b');
    appdata.settings[pixivDownloadDirSettingIndex] = source.root;
    await _installStartup();
    final pre = await preflightPixivLibraryMerge(
      from: source.root,
      to: target.root,
      options: _options(),
    );
    expect(pre.blockers, isEmpty);

    var thrown = false;
    debugPixivLibraryMergeStageHook = (stage) {
      if (!thrown && stage == 'item:root|pixiv5001:stagingCopy') {
        thrown = true;
        throw const FileSystemException(
            'No space left on device', null, OSError('ENOSPC', 28));
      }
    };
    final result = await startPixivLibraryMerge(
      from: source.root,
      to: target.root,
      expectedFingerprint: pre.fingerprint,
      options: _options(),
    );
    debugPixivLibraryMergeStageHook = null;
    expect(result.success, isFalse);
    expect(result.partial, isTrue);
    final report = result.report!;
    final failedItem =
        report.items.singleWhere((i) => i.workId == 'pixiv5001');
    expect(failedItem.state, MergeItemState.failed);
    expect(failedItem.failedReason, MergeReasonCode.copyFailed.wire);
    expect(failedItem.stage, MergeItemStage.stagingCopying);
    final okItem = report.items.singleWhere((i) => i.workId == 'pixiv5002');
    expect(okItem.state, MergeItemState.success);
    expect(report.summary.movedCount, 1);
    expect(report.summary.failedCount, 1);
    expect(report.currentRoot, p.normalize(source.root));
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(source.root));
    expect(residualPixivRootsSnapshot(), isEmpty);
    expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
    expect(File(p.join(source.root, 'one', '001.jpg')).existsSync(), isTrue);
    expect(Directory(p.join(target.root, 'one')).existsSync(), isFalse);
    expect(File(p.join(target.root, 'two', '001.jpg')).existsSync(), isTrue);
    expect(Directory(p.join(source.root, 'two')).existsSync(), isFalse);
    final journal = MergeJournalStore.forDataPath(App.dataPath).readJournal();
    expect(journal.isValid, isTrue);
    expect(journal.journal!.phase, MergePhase.failed);
    // 失败项的自有 staging 记录可被恢复识别（空目录/部分内容），源未动。
    expect(journal.journal!.items.any((i) => i.state == MergeItemState.failed), isTrue);

    final resumed = await resumePixivLibraryMerge(options: _options());
    expect(resumed.success, isTrue, reason: resumed.error);
    expect(resumed.report!.summary.movedCount, 2);
    expect(resumed.report!.summary.failedCount, 0);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(target.root));
    expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    expect(File(p.join(target.root, 'one', '001.jpg')).existsSync(), isTrue);
    expect(File(p.join(target.root, 'two', '001.jpg')).existsSync(), isTrue);
    expect(Directory(p.join(source.root, 'one')).existsSync(), isFalse);
  });

  test('单条 verify / 目标 DB 登记失败：failed 后继续其他项；清除故障恢复完成', () async {
    for (final point in <String>['stagingVerify', 'targetRegister']) {
      await _resetState();
      _caseCounter++;
      _currentCase = _Case(Directory(p.join(_workspace.path, 'case_$_caseCounter'))
        ..createSync(recursive: true));
      final source = _currentCase.newLibrary('vf_${point}_source');
      final target = _currentCase.newLibrary('vf_${point}_target');
      await source.initialize();
      await target.initialize();
      await _addWork(source.folder('root'),
          id: 'pixiv5101', name: 'bad', form: 'dir', content: 'a');
      await _addWork(source.folder('root'),
          id: 'pixiv5102', name: 'good', form: 'dir', content: 'b');
      appdata.settings[pixivDownloadDirSettingIndex] = source.root;
      await _installStartup();
      final pre = await preflightPixivLibraryMerge(
        from: source.root,
        to: target.root,
        options: _options(),
      );
      expect(pre.blockers, isEmpty);
      var thrown = false;
      debugPixivLibraryMergeStageHook = (stage) {
        if (!thrown && stage == 'item:root|pixiv5101:$point') {
          thrown = true;
          throw FileSystemException('injected failure at $point', null);
        }
      };
      final result = await startPixivLibraryMerge(
        from: source.root,
        to: target.root,
        expectedFingerprint: pre.fingerprint,
        options: _options(),
      );
      debugPixivLibraryMergeStageHook = null;
      expect(result.success, isFalse, reason: 'point=$point');
      expect(result.partial, isTrue);
      final failed = result.report!.items
          .singleWhere((i) => i.workId == 'pixiv5101');
      expect(failed.state, MergeItemState.failed);
      expect(
          failed.failedReason,
          anyOf(
            MergeReasonCode.stagingVerifyFailed.wire,
            MergeReasonCode.targetRowRegisterFailed.wire,
          ));
      final okItem = result.report!.items
          .singleWhere((i) => i.workId == 'pixiv5102');
      expect(okItem.state, MergeItemState.success);
      expect(result.report!.summary.movedCount, 1);
      expect(result.report!.summary.failedCount, 1);
      expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(source.root));
      expect(residualPixivRootsSnapshot(), isEmpty);
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
      expect(File(p.join(source.root, 'bad', '001.jpg')).existsSync(), isTrue);
      expect(Directory(p.join(source.root, 'good')).existsSync(), isFalse);
      // 目标无 bad 行；good 行已存在。
      expect(_idsIn(target.root).contains('pixiv5101'), isFalse);
      expect(_idsIn(target.root).contains('pixiv5102'), isTrue);

      final resumed = await resumePixivLibraryMerge(options: _options());
      expect(resumed.success, isTrue, reason: 'point=$point: ${resumed.error}');
      expect(resumed.report!.summary.movedCount, 2);
      expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(target.root));
      expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
      expect(File(p.join(target.root, 'bad', '001.jpg')).existsSync(), isTrue);
      expect(Directory(p.join(source.root, 'bad')).existsSync(), isFalse);
    }
  });

  test('封面严格登记失败：项 failed/行不回滚/源不删/不切根；恢复只重试封面、不重复 INSERT', () async {
    final source = _currentCase.newLibrary('coverfail_source');
    final target = _currentCase.newLibrary('coverfail_target');
    await source.initialize();
    await target.initialize();
    await _addWork(source.folder('root'),
        id: 'pixiv6001', name: 'coverwork', form: 'dir', content: 'c');
    appdata.settings[pixivDownloadDirSettingIndex] = source.root;
    await _installStartup();
    final pre = await preflightPixivLibraryMerge(
      from: source.root,
      to: target.root,
      options: _options(),
    );
    expect(pre.blockers, isEmpty);

    var failCover = true;
    var coverCalls = 0;
    Future<LocalCoverRegistrationResult> registrar(
      DownloadedItem item, {
      required String rootPath,
      required String directory,
    }) async {
      coverCalls++;
      if (failCover) {
        return LocalCoverRegistrationResult.failure(
          'fixture cover fail',
          workPath: p.join(rootPath, directory),
        );
      }
      return LocalLibraryManager().registerDownloadedCoverForMerge(
        item,
        rootPath: rootPath,
        directory: directory,
      );
    }

    final result = await startPixivLibraryMerge(
      from: source.root,
      to: target.root,
      expectedFingerprint: pre.fingerprint,
      options: _options(cover: registrar),
    );
    expect(result.success, isFalse);
    expect(result.partial, isTrue);
    final item = result.report!.items.single;
    expect(item.state, MergeItemState.failed);
    expect(item.failedReason, MergeReasonCode.targetCoverRegistrationFailed.wire);
    expect(item.targetCoverStatus, MergeCoverStatus.failed);
    expect(item.coverFailure, contains('fixture cover fail'));
    expect(coverCalls, 1);
    // 目标行/实体已提交、不回滚；源不删、不切根。
    expect(_idsIn(target.root).where((id) => id == 'pixiv6001'), hasLength(1));
    expect(Directory(p.join(target.root, 'coverwork')).existsSync(), isTrue);
    expect(File(p.join(source.root, 'coverwork', '001.jpg')).existsSync(), isTrue);
    expect(_idsIn(source.root).contains('pixiv6001'), isTrue);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(source.root));
    expect(residualPixivRootsSnapshot(), isEmpty);
    expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
    final firstJournal = MergeJournalStore.forDataPath(App.dataPath).readJournal().journal!;
    final firstRowDigest = firstJournal.items.single.targetRowDigest;
    expect(firstRowDigest, isNotNull);

    failCover = false;
    final resumed = await resumePixivLibraryMerge(
        options: _options(cover: registrar));
    expect(resumed.success, isTrue, reason: resumed.error);
    expect(coverCalls, 2);
    expect(resumed.report!.items.single.state, MergeItemState.success);
    expect(resumed.report!.items.single.targetCoverStatus,
        MergeCoverStatus.registered);
    expect(_idsIn(target.root).where((id) => id == 'pixiv6001'), hasLength(1));
    expect(Directory(p.join(source.root, 'coverwork')).existsSync(), isFalse);
    expect(File(p.join(target.root, 'coverwork', '001.jpg')).existsSync(), isTrue);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(target.root));
    expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
  });

  test('发布前外部同名文件出现：冲突不覆盖外部/源保留/不登记；恢复清理自有 staging 后按冲突完成', () async {
    final source = _currentCase.newLibrary('occupied_source');
    final target = _currentCase.newLibrary('occupied_target');
    await source.initialize();
    await target.initialize();
    await _addWork(source.folder('root'),
        id: 'pixiv7001', name: 'extwork', form: 'dir', content: 'src');
    appdata.settings[pixivDownloadDirSettingIndex] = source.root;
    await _installStartup();
    final pre = await preflightPixivLibraryMerge(
      from: source.root,
      to: target.root,
      options: _options(),
    );
    expect(pre.blockers, isEmpty);
    final finalPath = p.join(target.root, 'extwork');
    var injected = false;
    debugPixivLibraryMergeStageHook = (stage) {
      if (!injected && stage == 'item:root|pixiv7001:stagingVerified') {
        injected = true;
        File(finalPath).writeAsStringSync('external-content', flush: true);
      }
    };
    final result = await startPixivLibraryMerge(
      from: source.root,
      to: target.root,
      expectedFingerprint: pre.fingerprint,
      options: _options(),
    );
    debugPixivLibraryMergeStageHook = null;
    expect(result.success, isFalse);
    final item = result.report!.items.single;
    expect(item.state, MergeItemState.conflict);
    expect(item.reason, MergeReasonCode.targetNameOccupiedAtPublish.wire);
    expect(result.report!.ownedResidualPaths, isNotEmpty);
    expect(result.report!.ownedResidualPaths.any((x) => x.contains('.pixiv_merge_staging_')), isTrue);
    expect(File(finalPath).readAsStringSync(), 'external-content');
    expect(File(p.join(source.root, 'extwork', '001.jpg')).existsSync(), isTrue);
    expect(_idsIn(target.root).contains('pixiv7001'), isFalse);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(source.root));
    expect(residualPixivRootsSnapshot(), isEmpty);
    expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);

    // 恢复：清理冲突项的自有 staging（源/外部不动），冲突项保持留源，仍可完成切根。
    final resumed = await resumePixivLibraryMerge(options: _options());
    expect(resumed.success, isTrue, reason: resumed.error);
    final resumedItem = resumed.report!.items.single;
    expect(resumedItem.state, MergeItemState.conflict);
    expect(File(finalPath).readAsStringSync(), 'external-content');
    expect(File(p.join(source.root, 'extwork', '001.jpg')).existsSync(), isTrue);
    expect(_idsIn(target.root).contains('pixiv7001'), isFalse);
    expect(resumed.report!.ownedResidualPaths, isEmpty);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(target.root));
    expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
  });

  test('publishIncomplete：不自动重写/删除/覆盖 final；再次恢复仍拒；人工移走半成品后恢复完成', () async {
    final source = _currentCase.newLibrary('incomplete_source');
    final target = _currentCase.newLibrary('incomplete_target');
    await source.initialize();
    await target.initialize();
    await _addWork(source.folder('root'),
        id: 'pixiv8001', name: '图片8001.jpg', form: 'image', content: 'img');
    appdata.settings[pixivDownloadDirSettingIndex] = source.root;
    await _installStartup();
    final sourceBytes =
        File(p.join(source.root, '图片8001.jpg')).readAsBytesSync();
    final finalPath = p.join(target.root, '图片8001.jpg');
    final pre = await preflightPixivLibraryMerge(
      from: source.root,
      to: target.root,
      options: _options(),
    );
    expect(pre.blockers, isEmpty);
    var injected = false;
    debugPixivLibraryMergeStageHook = (stage) {
      if (!injected && stage == 'item:root|pixiv8001:publishAfterWrite') {
        injected = true;
        final file = File(finalPath);
        final bytes = file.readAsBytesSync();
        file.writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2), flush: true);
        throw FileSystemException(
            'No space left on device', finalPath, const OSError('ENOSPC', 28));
      }
    };
    final result = await startPixivLibraryMerge(
      from: source.root,
      to: target.root,
      expectedFingerprint: pre.fingerprint,
      options: _options(),
    );
    debugPixivLibraryMergeStageHook = null;
    expect(result.success, isFalse);
    final item = result.report!.items.single;
    expect(item.state, MergeItemState.failed);
    expect(item.failedReason, MergeReasonCode.publishIncomplete.wire);
    expect(item.isPublishIncomplete, isTrue);
    expect(item.finalPath, finalPath);
    expect(item.stagingPath, isNotNull);
    expect(Directory(item.stagingPath!).existsSync(), isTrue);
    expect(item.handlingSteps, kPixivLibraryMergePublishIncompleteHandlingSteps);
    expect(_idsIn(target.root).contains('pixiv8001'), isFalse);
    expect(_idsIn(source.root).contains('pixiv8001'), isTrue);
    expect(File(p.join(source.root, '图片8001.jpg')).existsSync(), isTrue);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(source.root));
    expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
    final partialBytes = File(finalPath).readAsBytesSync();
    expect(partialBytes.length, lessThan(sourceBytes.length));
    expect(result.report!.ownedResidualPaths, isNotEmpty);
    expect(result.report!.errors.join('\n'), contains('publishIncomplete'));

    // 再次恢复：final 仍是不完整半成品 → 继续停住，不重写/不删除/不登记。
    final second = await resumePixivLibraryMerge(options: _options());
    expect(second.success, isFalse);
    final item2 = second.report!.items.single;
    expect(item2.failedReason, MergeReasonCode.publishIncomplete.wire);
    expect(File(finalPath).readAsBytesSync(), partialBytes);
    expect(Directory(item.stagingPath!).existsSync(), isTrue);
    expect(_idsIn(target.root).contains('pixiv8001'), isFalse);
    expect(_idsIn(source.root).contains('pixiv8001'), isTrue);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(source.root));
    expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);

    // 人工移走半成品（用户操作，不是应用自动清理）后再显式恢复。
    final removed = File(p.join(_currentCase.root.path, 'manual_half_8001.jpg'));
    File(finalPath).renameSync(removed.path);
    final third = await resumePixivLibraryMerge(options: _options());
    expect(third.success, isTrue, reason: third.error);
    expect(third.report!.items.single.state, MergeItemState.success);
    expect(File(finalPath).readAsBytesSync(), sourceBytes);
    expect(_idsIn(target.root).where((id) => id == 'pixiv8001'), hasLength(1));
    expect(File(p.join(source.root, '图片8001.jpg')).existsSync(), isFalse);
    expect(File(removed.path).readAsBytesSync(), partialBytes);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(target.root));
    expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    expect(third.report!.ownedResidualPaths, isEmpty);
  });

  test('停止在条目边界：当前项完成后不再开始下一项；不自动回滚/续跑；显式恢复完成', () async {
    final source = _currentCase.newLibrary('stop_source');
    final target = _currentCase.newLibrary('stop_target');
    await source.initialize();
    await target.initialize();
    await _addWork(source.folder('root'),
        id: 'pixiv9001', name: 'first', form: 'dir', content: 'a');
    await _addWork(source.folder('root'),
        id: 'pixiv9002', name: 'second', form: 'dir', content: 'b');
    appdata.settings[pixivDownloadDirSettingIndex] = source.root;
    await _installStartup();
    final pre = await preflightPixivLibraryMerge(
      from: source.root,
      to: target.root,
      options: _options(),
    );
    expect(pre.blockers, isEmpty);
    var askedStop = false;
    Future<LocalCoverRegistrationResult> stopAfterFirst(
      DownloadedItem item, {
      required String rootPath,
      required String directory,
    }) async {
      final r = await LocalLibraryManager().registerDownloadedCoverForMerge(
        item,
        rootPath: rootPath,
        directory: directory,
      );
      if (!askedStop) {
        askedStop = true;
        final ok = await requestPixivLibraryMergeStop();
        expect(ok, isTrue);
      }
      return r;
    }

    final result = await startPixivLibraryMerge(
      from: source.root,
      to: target.root,
      expectedFingerprint: pre.fingerprint,
      options: _options(cover: stopAfterFirst),
    );
    expect(result.success, isFalse);
    expect(result.stopped, isTrue);
    expect(result.partial, isTrue);
    final report = result.report!;
    expect(report.phase, MergePhase.stopped);
    expect(report.stopRequested, isTrue);
    expect(report.summary.movedCount, 1);
    expect(report.summary.unprocessedCount, 1);
    final first = report.items.singleWhere((i) => i.workId == 'pixiv9001');
    final second = report.items.singleWhere((i) => i.workId == 'pixiv9002');
    expect(first.state, MergeItemState.success);
    expect(second.state, MergeItemState.unprocessed);
    expect(second.reason, MergeReasonCode.stoppedByUser.wire);
    expect(File(p.join(target.root, 'first', '001.jpg')).existsSync(), isTrue);
    expect(Directory(p.join(target.root, 'second')).existsSync(), isFalse);
    expect(_idsIn(target.root).contains('pixiv9002'), isFalse);
    expect(File(p.join(source.root, 'second', '001.jpg')).existsSync(), isTrue);
    expect(_idsIn(source.root).contains('pixiv9002'), isTrue);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(source.root));
    expect(residualPixivRootsSnapshot(), isEmpty);
    expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
    expect(MigrationTaskController.instance.isRunning, isFalse);
    final stoppedJournal = MergeJournalStore.forDataPath(App.dataPath).readJournal().journal!;
    expect(stoppedJournal.stopRequested, isTrue);
    expect(stoppedJournal.phase, MergePhase.stopped);
    // 停止后不自动续跑：没有用户操作不会再执行。
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(_idsIn(target.root).contains('pixiv9002'), isFalse);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(source.root));

    // 显式恢复：清除停止标志，未开始项重新按计划处理，已完成项不重复。
    final resumed = await resumePixivLibraryMerge(options: _options());
    expect(resumed.success, isTrue, reason: resumed.error);
    expect(resumed.report!.summary.movedCount, 2);
    expect(File(p.join(target.root, 'first', '001.jpg')).existsSync(), isTrue);
    expect(File(p.join(target.root, 'second', '001.jpg')).existsSync(), isTrue);
    expect(Directory(p.join(source.root, 'second')).existsSync(), isFalse);
    expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(target.root));
    expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    expect(_fence!.acquired, hasLength(2));
    expect(_fence!.released, hasLength(2));
  });

  test('源根元数据/operations/回收站/源封面 scope 不因合并被删改', () async {
    final source = _currentCase.newLibrary('meta_source');
    final target = _currentCase.newLibrary('meta_target');
    await source.initialize();
    await target.initialize();
    final sourceSub = await source.createFolder('源保留夹');
    await _addWork(source.folder('root'),
        id: 'pixiv9901', name: 'metawork', form: 'dir', content: 'm');
    await _addWork(sourceSub,
        id: 'pixiv9902', name: 'metakeep', form: 'dir', content: 'k');
    await _addWork(target.folder('root'),
        id: 'pixiv9902', name: 'metatargetkeep', form: 'dir', content: 'k');
    // 完成态的旧 operations 行（非 ready 的其它 kind 不会被维护误伤）。
    final srcDb = sqlite3.open(p.join(source.root, 'download.db'));
    try {
      srcDb.execute(
        'INSERT INTO pixiv_operations(id,kind,payload,stage,error) VALUES(?,?,?,?,NULL)',
        <Object?>['op-metadata', 'create', '{"folderId":"keep"}', 'complete'],
      );
    } finally {
      srcDb.dispose();
    }
    File(p.join(source.root, '.nomedia')).writeAsStringSync('', flush: true);
    File(p.join(target.root, '.nomedia')).writeAsStringSync('', flush: true);
    // 无关回收站记录：不阻塞、不因合并被 relocate/改写。
    final trashFile = File(p.join(App.dataPath, 'local_trash.db'));
    final trashDb = sqlite3.open(trashFile.path);
    try {
      trashDb.execute('CREATE TABLE local_trash(id TEXT PRIMARY KEY, '
          'original_path TEXT, trashed_path TEXT, source_db_path TEXT, '
          'snapshot_json TEXT)');
      trashDb.execute(
        'INSERT INTO local_trash VALUES(?,?,?,?,?)',
        <Object?>[
          't-metadata',
          p.join(_currentCase.root.path, 'unrelated_trash_original'),
          '',
          '',
          '{}',
        ],
      );
    } finally {
      trashDb.dispose();
    }
    final trashBytes = trashFile.readAsBytesSync();
    final sourceLibId = source.folder('root').libraryId;
    final sourceFolderRows = sqlite3
        .open(p.join(source.root, 'download.db'), mode: OpenMode.readOnly);
    final rootsBefore = <Map<String, Object?>>[
      for (final r in sourceFolderRows
          .select('SELECT id,name,path,position,is_default,state FROM pixiv_folders ORDER BY id'))
        Map<String, Object?>.from(r),
    ];
    sourceFolderRows.dispose();
    final sourceSubIdentityBefore = _sqliteRows(
        p.join(sourceSub.path, 'download.db'),
        'SELECT * FROM pixiv_folder_identity');
    final sourceOpKeysBefore = <String>[
      for (final row in _sqliteRows(p.join(source.root, 'download.db'),
          'SELECT id,kind,stage FROM pixiv_operations ORDER BY id'))
        '${row['id']}|${row['kind']}|${row['stage']}',
    ];
    appdata.settings[pixivDownloadDirSettingIndex] = source.root;
    await _installStartup();
    final pre = await preflightPixivLibraryMerge(
      from: source.root,
      to: target.root,
      options: _options(),
    );
    expect(pre.blockers, isEmpty, reason: pre.blockers.map((b) => b.code).join(','));
    expect(pre.summary.movedCount, 1);
    expect(pre.summary.duplicateCount, 1);
    final result = await startPixivLibraryMerge(
      from: source.root,
      to: target.root,
      expectedFingerprint: pre.fingerprint,
      options: _options(),
    );
    expect(result.success, isTrue, reason: result.error);
    // 回收站文件字节原样；无 root_move journal；无 .pixiv_folder_trash 新建。
    expect(trashFile.readAsBytesSync(), trashBytes);
    expect(File(p.join(App.dataPath, 'pixiv_root_move.json')).existsSync(), isFalse);
    expect(Directory(p.join(source.root, '.pixiv_folder_trash')).existsSync(), isFalse);
    // 源 ops / library / folders 元数据不变。
    final srcAfter = sqlite3.open(p.join(source.root, 'download.db'), mode: OpenMode.readOnly);
    try {
      expect(srcAfter.select('SELECT id FROM pixiv_library').single['id'], sourceLibId);
      expect(
        <Map<String, Object?>>[
          for (final r in srcAfter.select(
              'SELECT id,name,path,position,is_default,state FROM pixiv_folders ORDER BY id'))
            Map<String, Object?>.from(r),
        ],
        rootsBefore,
      );
      final ops = srcAfter.select('SELECT id,kind,stage FROM pixiv_operations ORDER BY id');
      expect(
        <String>[
          for (final r in ops) '${r['id']}|${r['kind']}|${r['stage']}',
        ],
        sourceOpKeysBefore,
      );
      expect(ops.any((r) => r['id'] == 'op-metadata'), isTrue);
    } finally {
      srcAfter.dispose();
    }
    expect(_sqliteRows(
        p.join(sourceSub.path, 'download.db'), 'SELECT * FROM pixiv_folder_identity'),
        sourceSubIdentityBefore);
    expect(File(p.join(source.root, '.nomedia')).existsSync(), isTrue);
    expect(File(p.join(target.root, '.nomedia')).existsSync(), isTrue);
    // 源 folder 目录/子库保留；成功项源行消失、重复项行与实体保留。
    expect(Directory(sourceSub.path).existsSync(), isTrue);
    expect(File(p.join(sourceSub.path, 'download.db')).existsSync(), isTrue);
    expect(File(p.join(sourceSub.path, 'metakeep', '001.jpg')).existsSync(), isTrue);
    expect(_idsIn(sourceSub.path).contains('pixiv9902'), isTrue);
    expect(_idsIn(target.root).where((id) => id == 'pixiv9902'), hasLength(1));
  });
}

extension on MergeRetainedItem {
  String get pathText => <String?>[sourcePath, targetPath].whereType<String>().join('|');
}

List<String> _idsIn(String folderPath) {
  final db = sqlite3.open(p.join(folderPath, 'download.db'), mode: OpenMode.readOnly);
  try {
    return <String>[
      for (final row in db.select('SELECT id FROM download'))
        row['id']?.toString() ?? '',
    ];
  } finally {
    db.dispose();
  }
}

List<Map<String, Object?>> _sqliteRows(String dbPath, String sql) {
  final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
  try {
    return <Map<String, Object?>>[
      for (final row in db.select(sql)) Map<String, Object?>.from(row),
    ];
  } finally {
    db.dispose();
  }
}
