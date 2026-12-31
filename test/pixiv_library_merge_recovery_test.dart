// Pixiv 下载根合并：崩溃/中断/恢复/停止/放弃矩阵（计划 §11.3）。
//
// 通过 `debugPixivLibraryMergeStageHook` 在真实状态机的持久化/副作用点抛
// `PixivLibraryMergeSimulatedCrash` 模拟进程被杀；每次重建 gate/barrier/服务
// 内存态并从 journal 显式恢复。全部夹具在临时目录，不触碰真实用户数据。

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/archive/archive_registry.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart'
    show pixivDownloadDirSettingIndex;
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart'
    show residualPixivRootsSnapshot;
import 'package:picakeep/foundation/pixiv_library_merge.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:picakeep/foundation/pixiv_library_merge_history_barrier.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/merge_temp_directory.dart';

class _FakeQueueFence implements PixivLibraryMergeQueueFence {
  int acquires = 0;
  int releases = 0;

  @override
  Future<void> acquirePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request) async {
    acquires++;
  }

  @override
  Future<void> releasePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request) async {
    releases++;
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
  PixivLibrary newLibrary(String name) {
    final dir = Directory(p.join(root.path, 'libs', name))
      ..createSync(recursive: true);
    return PixivLibrary(dir.path);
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

Future<String> _addWork(
  PixivFolder folder, {
  required String id,
  required String name,
  String form = 'dir',
  String content = 'v1',
}) async {
  final path = p.join(folder.path, name);
  final bytes = utf8.encode('$content-$id');
  if (form == 'dir') {
    Directory(path).createSync(recursive: true);
    File(p.join(path, '001.jpg')).writeAsBytesSync(bytes, flush: true);
    File(p.join(path, 'cover.jpg'))
        .writeAsBytesSync(utf8.encode('cover-$content-$id'), flush: true);
  } else if (form == 'image') {
    File(path).writeAsBytesSync(bytes, flush: true);
  } else {
    throw ArgumentError('form=$form');
  }
  final db = sqlite3.open(p.join(folder.path, 'download.db'));
  try {
    db.execute(
      'INSERT INTO download(id,title,subtitle,time,directory,size,json) VALUES(?,?,?,?,?,?,?)',
      <Object?>[
        id,
        '作品$id',
        '',
        1700000000000,
        name,
        bytes.length,
        _pixivJson(id, name: '作品$id'),
      ],
    );
  } finally {
    db.dispose();
  }
  return path;
}

Future<_MiniFixture> _singleMove({
  String tag = 'm',
  String id = 'pixiv9501',
  String name = 'work',
  String form = 'dir',
}) async {
  final source = _currentCase.newLibrary('${tag}_src');
  final target = _currentCase.newLibrary('${tag}_tgt');
  await source.initialize();
  await target.initialize();
  await _addWork(source.folder('root'), id: id, name: name, form: form);
  appdata.settings[pixivDownloadDirSettingIndex] = source.root;
  await _installStartup();
  return _MiniFixture(source, target, id, name, form);
}

class _MiniFixture {
  _MiniFixture(this.source, this.target, this.id, this.name, this.form);
  final PixivLibrary source;
  final PixivLibrary target;
  final String id;
  final String name;
  final String form;
  String get itemKey => 'root|$id';
}

PixivLibraryMergeOptions _options() {
  return PixivLibraryMergeOptions(
    historyDataRoots: <String>[App.dataPath],
    appVersion: 'test',
    downloadTasks: const <PixivLibraryMergeTaskSnapshot>[],
    downloadMigrationLocked: false,
    migrationTaskRunning: false,
    spaceProbe: (_) async => 1 << 40,
    applySettings: (target) async {
      appdata.settings[pixivDownloadDirSettingIndex] = target;
    },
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
  debugPixivLibraryMergeStageHook = null;
  PixivLibraryMergeGate.resetForTest();
  HistoryWriteBarrier.instance.resetForTest();
  HistoryTargetAliasRegistry.instance.resetForTest();
  appdata.settings[pixivDownloadDirSettingIndex] = '';
  appdata.settings[22] = '';
  PixivLibrary.hasPendingDownloads = null;
  for (final rel in <String>[
    'pixiv_library_locations.json',
    'pixiv_root_move.json',
    'local_trash.db',
    'history.db',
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

/// 模拟“进程重启”后的内存态：gate/barrier/alias 全清空（磁盘 journal/report
/// /history 保留），重新安装启动屏障与队列 fence；不自动 resume。
Future<void> _restart() async {
  final controller = MigrationTaskController.instance;
  if (controller.isRunning) {
    controller.finish(controller.current!.id, completed: false);
  }
  debugPixivLibraryMergeStageHook = null;
  PixivLibraryMergeGate.resetForTest();
  HistoryWriteBarrier.instance.resetForTest();
  HistoryTargetAliasRegistry.instance.resetForTest();
  try {
    await (await CoverLifecycleStore.forCurrentRoot()).close();
  } catch (_) {}
  await PixivLibraryMergeGate.installAtStartup(dataPath: App.dataPath);
  _fence = _FakeQueueFence();
  PixivLibraryMergeGate.registerQueueFence(_fence);
}

void _crashAt(String targetStage) {
  debugPixivLibraryMergeStageHook = (stage) {
    if (stage == targetStage) {
      throw PixivLibraryMergeSimulatedCrash(stage);
    }
  };
}

Future<PixivLibraryMergeResult> _start(
    _MiniFixture fx, {
    String? expectedFingerprint,
    PixivLibraryMergeOptions? options,
}) {
  return startPixivLibraryMerge(
    from: fx.source.root,
    to: fx.target.root,
    expectedFingerprint: expectedFingerprint,
    options: options ?? _options(),
  );
}

Future<String> _fingerprint(_MiniFixture fx) async {
  final pre = await preflightPixivLibraryMerge(
    from: fx.source.root,
    to: fx.target.root,
    options: _options(),
  );
  expect(pre.blockers, isEmpty,
      reason: pre.blockers.map((b) => '${b.code}: ${b.message}').join('\n'));
  return pre.fingerprint;
}

MergeJournal? _journalNow() {
  final r = MergeJournalStore.forDataPath(App.dataPath).readJournal();
  return r.isValid ? r.journal : null;
}

List<String> _idsIn(String folderPath) {
  final db = sqlite3.open(p.join(folderPath, 'download.db'),
      mode: OpenMode.readOnly);
  try {
    return <String>[
      for (final row in db.select('SELECT id FROM download'))
        row['id']?.toString() ?? '',
    ];
  } finally {
    db.dispose();
  }
}

void _writeHistoryDb({required String oldTarget, bool withFavorites = false}) {
  final db = sqlite3.open(p.join(App.dataPath, 'history.db'));
  try {
    db.execute('''
      CREATE TABLE IF NOT EXISTS history (
        target text primary key, title text, subtitle text, cover text,
        time int, type int, ep int, page int, readEpisode text, max_page int)
    ''');
    db.execute(
      'INSERT OR REPLACE INTO history(target,title,subtitle,cover,time,type,ep,page,readEpisode,max_page) '
      'VALUES(?,?,?,?,?,?,?,?,?,?)',
      <Object?>[oldTarget, '历史标题', '', '', 1700000000000, 6, 12, 3, '1,2,5', 30],
    );
    if (withFavorites) {
      db.execute('CREATE TABLE IF NOT EXISTS image_favorites ('
          'id text, title text, cover text, ep int, page int, other text, '
          'PRIMARY KEY(id, ep, page))');
      db.execute(
          'INSERT OR IGNORE INTO image_favorites VALUES(?,?,?,?,?,?)',
          <Object?>[oldTarget, 't', '', 1, 2, '']);
    }
  } finally {
    db.dispose();
  }
}

String _treeFingerprint(String root) {
  final parts = <String>[];
  void walk(Directory dir) {
    final entries = dir.listSync(followLinks: false)
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final entity in entries) {
      final rel = p.relative(entity.path, from: root);
      if (entity is File) {
        parts.add(
            'F|$rel|${entity.lengthSync()}|${entity.readAsBytesSync().join(',')}');
      } else if (entity is Directory) {
        parts.add('D|$rel');
        walk(entity);
      } else if (entity is Link) {
        parts.add('L|$rel');
      }
    }
  }

  final dir = Directory(root);
  if (dir.existsSync()) walk(dir);
  return parts.join('\n');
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
    _workspace = await createMergeTempDirectory('pk_merge_d_recover_');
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
    if (controller.isRunning) {
      controller.finish(controller.current!.id, completed: false);
    }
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

  group('崩溃恢复：journal/探针/文件夹/staging', () {
    test('journal:prepared 后崩溃（targetWritesStarted=false）→ 显式恢复成功', () async {
      final fx = await _singleMove(tag: 'prepared');
      final fp = await _fingerprint(fx);
      _crashAt('journal:prepared');
      await expectLater(_start(fx, expectedFingerprint: fp),
          throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
      debugPixivLibraryMergeStageHook = null;
      final journal = _journalNow()!;
      expect(journal.targetWritesStarted, isFalse);
      expect(journal.phase, MergePhase.prepared);
      expect(Directory(p.join(fx.target.root, 'work')).existsSync(), isFalse);
      expect(File(p.join(fx.source.root, 'work', '001.jpg')).existsSync(), isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(fx.source.root));
      expect(MigrationTaskController.instance.isRunning, isFalse);

      await _restart();
      final resumed = await resumePixivLibraryMerge(options: _options());
      expect(resumed.success, isTrue, reason: resumed.error);
      expect(File(p.join(fx.target.root, 'work', '001.jpg')).existsSync(), isTrue);
      expect(Directory(p.join(fx.source.root, 'work')).existsSync(), isFalse);
      expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
      expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(fx.target.root));
    });

    test('放弃窗口：targetWritesStarted=false 可放弃（只清自有 journal/.part）；true 拒绝', () async {
      final fx = await _singleMove(tag: 'abandon');
      final fp = await _fingerprint(fx);
      _crashAt('journal:prepared');
      await expectLater(_start(fx, expectedFingerprint: fp),
          throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
      debugPixivLibraryMergeStageHook = null;
      final srcBefore = _idsIn(fx.source.root);
      // 写一个自有 .part 残留，放弃应清理（归自有）。
      File('${MergeJournalStore.forDataPath(App.dataPath).journalPath}.part')
          .writeAsStringSync('{partial');
      expect(await abandonPixivLibraryMergeBeforeTargetWrite(), isTrue);
      expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
      expect(
          File(MergeJournalStore.forDataPath(App.dataPath).journalPartPath)
              .existsSync(),
          isFalse);
      expect(_idsIn(fx.source.root), srcBefore);
      expect(Directory(p.join(fx.target.root, 'work')).existsSync(), isFalse);
      expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(fx.source.root));
      // 已无 journal：再次放弃 false，resume noop。
      expect(await abandonPixivLibraryMergeBeforeTargetWrite(), isFalse);
      final noop = await resumePixivLibraryMerge(options: _options());
      expect(noop.noop, isTrue);
      expect(noop.success, isFalse);

      // 第二次：越出放弃窗口后拒绝（journal 保留）。
      await _resetState();
      _caseCounter++;
      _currentCase = _Case(
          Directory(p.join(_workspace.path, 'case_$_caseCounter'))..createSync(recursive: true));
      final fx2 = await _singleMove(tag: 'abandon2');
      final fp2 = await _fingerprint(fx2);
      _crashAt('journal:targetWritesStarted');
      await expectLater(_start(fx2, expectedFingerprint: fp2),
          throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
      debugPixivLibraryMergeStageHook = null;
      final journal = _journalNow()!;
      expect(journal.targetWritesStarted, isTrue);
      await expectLater(abandonPixivLibraryMergeBeforeTargetWrite(),
          throwsA(isA<StateError>()));
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
      expect(_journalNow(), isNotNull);
      await _restart();
      final resumed = await resumePixivLibraryMerge(options: _options());
      expect(resumed.success, isTrue, reason: resumed.error);
    });

    test('probe 创建后崩溃 → 恢复清理 journal 记录的自有 probe 并继续成功', () async {
      final fx = await _singleMove(tag: 'probe');
      final fp = await _fingerprint(fx);
      _crashAt('probe:created:source');
      await expectLater(_start(fx, expectedFingerprint: fp),
          throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
      debugPixivLibraryMergeStageHook = null;
      final journal = _journalNow()!;
      expect(journal.targetWritesStarted, isTrue);
      final probeRecord = (journal.ownedPaths['probes'] as List)
          .cast<Map>()
          .singleWhere((r) => r['side'] == 'source');
      final probePath = probeRecord['path'] as String;
      expect(File(probePath).existsSync(), isTrue);
      expect(probeRecord['state'], 'created');
      expect(Directory(p.join(fx.target.root, 'work')).existsSync(), isFalse);

      await _restart();
      final resumed = await resumePixivLibraryMerge(options: _options());
      expect(resumed.success, isTrue, reason: resumed.error);
      expect(File(probePath).existsSync(), isFalse);
      expect(File(p.join(fx.source.root, '.pixiv_merge_probe_${journal.mergeId}'))
          .existsSync(), isFalse);
      expect(resumed.report!.ownedResidualPaths, isEmpty);
      expect(File(p.join(fx.target.root, 'work', '001.jpg')).existsSync(), isTrue);
      expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    });

    test('新文件夹创建各步崩溃（intent 后 / created 后）→ 恢复不重建/不改名/不重复建库', () async {
      for (final point in <String>['intent', 'created']) {
        await _resetState();
        _caseCounter++;
        _currentCase = _Case(Directory(p.join(_workspace.path, 'case_$_caseCounter'))
          ..createSync(recursive: true));
        final source = _currentCase.newLibrary('folder_${point}_src');
        final target = _currentCase.newLibrary('folder_${point}_tgt');
        await source.initialize();
        await target.initialize();
        final sf = await source.createFolder('子夹');
        await _addWork(sf,
            id: 'pixiv9301', name: 'subwork', form: 'dir', content: 's');
        appdata.settings[pixivDownloadDirSettingIndex] = source.root;
        await _installStartup();
        final fx = _MiniFixture(source, target, 'pixiv9301', 'subwork', 'dir');
        final fp = await _fingerprint(fx);
        _crashAt('folder:${sf.id}:$point');
        await expectLater(_start(fx, expectedFingerprint: fp),
            throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
        debugPixivLibraryMergeStageHook = null;
        final journal = _journalNow()!;
        final mapping =
            journal.folders.singleWhere((f) => f.sourceFolderId == sf.id);
        expect(mapping.isNew, isTrue);
        expect(mapping.targetName, '子夹（合并）');
        if (point == 'intent') {
          expect(mapping.state, MergeFolderState.planned);
        } else {
          expect(mapping.state, MergeFolderState.created);
        }
        await _restart();
        final resumed = await resumePixivLibraryMerge(options: _options());
        expect(resumed.success, isTrue, reason: 'point=$point: ${resumed.error}');
        final afterFolders = target.folders();
        expect(afterFolders.where((f) => f.name == '子夹（合并）'), hasLength(1));
        expect(File(p.join(target.root, '子夹（合并）', 'subwork', '001.jpg'))
            .existsSync(), isTrue);
        expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(target.root));
        final afterJournal = _journalNow();
        expect(afterJournal, isNull);
      }
    });

    test('复制/校验/staging 确认各点崩溃 → 恢复幂等（不把未登记副本误判 duplicate，不重复行）', () async {
      final points = <String>[
        'stagingCopying',
        'stagingCopy',
        'stagingCopied',
        'stagingVerify',
        'stagingVerified',
      ];
      for (var i = 0; i < points.length; i++) {
        await _resetState();
        _caseCounter++;
        _currentCase = _Case(Directory(p.join(_workspace.path, 'case_$_caseCounter'))
          ..createSync(recursive: true));
        final id = 'pixiv94${10 + i}';
        final fx = await _singleMove(tag: 'stg$i', id: id, name: 'w$i');
        final fp = await _fingerprint(fx);
        _crashAt('item:${fx.itemKey}:${points[i]}');
        await expectLater(_start(fx, expectedFingerprint: fp),
            throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
        debugPixivLibraryMergeStageHook = null;
        // 崩溃时还没有目标登记行（绝不把中断残留当 duplicate 跳过）。
        expect(_idsIn(fx.target.root).contains(id), isFalse);
        final journal = _journalNow()!;
        expect(journal.items.single.state, MergeItemState.move);
        await _restart();
        final resumed = await resumePixivLibraryMerge(options: _options());
        expect(resumed.success, isTrue,
            reason: 'point=${points[i]}: ${resumed.error}');
        expect(resumed.report!.items.single.state, MergeItemState.success);
        expect(_idsIn(fx.target.root).where((x) => x == id), hasLength(1));
        expect(File(p.join(fx.target.root, 'w$i', '001.jpg')).existsSync(), isTrue);
        expect(Directory(p.join(fx.source.root, 'w$i')).existsSync(), isFalse);
        expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(fx.target.root));
      }
    });
  });

  group('崩溃恢复：发布/登记/封面/源清理', () {
    test('publish/claim/published 各点崩溃 → 恢复认已发布/半成品人工处置后恢复', () async {
      final points = <String>[
        'publishIntended',
        'publishAfterWrite',
        'published',
        'publishAfterCreate',
        'publishClaimed',
      ];
      for (var i = 0; i < points.length; i++) {
        await _resetState();
        _caseCounter++;
        _currentCase = _Case(Directory(p.join(_workspace.path, 'case_$_caseCounter'))
          ..createSync(recursive: true));
        final id = 'pixiv96${10 + i}';
        final fx = await _singleMove(
            tag: 'pub$i', id: id, name: 'img$i.jpg', form: 'image');
        final fp = await _fingerprint(fx);
        final finalPath = p.join(fx.target.root, 'img$i.jpg');
        _crashAt('item:${fx.itemKey}:${points[i]}');
        await expectLater(_start(fx, expectedFingerprint: fp),
            throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
        debugPixivLibraryMergeStageHook = null;
        expect(_idsIn(fx.target.root).contains(id), isFalse);
        await _restart();
        final first = await resumePixivLibraryMerge(options: _options());
        if (first.success) {
          // publishIntended / publishAfterWrite / published：直接幂等继续。
          expect(points[i], anyOf('publishIntended', 'publishAfterWrite', 'published'));
          expect(first.report!.items.single.state, MergeItemState.success);
        } else {
          // 独占创建后/claim 后：final 半成品 → failed/publishIncomplete，不自动处理。
          expect(points[i], anyOf('publishAfterCreate', 'publishClaimed'));
          final item = first.report!.items.single;
          expect(item.state, MergeItemState.failed);
          expect(item.failedReason, MergeReasonCode.publishIncomplete.wire);
          expect(File(finalPath).existsSync(), isTrue);
          expect(File(finalPath).lengthSync(), 0); // 空/不完整，未写成功
          expect(_idsIn(fx.target.root).contains(id), isFalse);
          expect(File(p.join(fx.source.root, 'img$i.jpg')).existsSync(), isTrue);
          expect(appdata.settings[pixivDownloadDirSettingIndex],
              p.normalize(fx.source.root));
          // 再恢复仍拒绝自动成功（不重写/不删除）。
          final second = await resumePixivLibraryMerge(options: _options());
          expect(second.success, isFalse);
          expect(second.report!.items.single.failedReason,
              MergeReasonCode.publishIncomplete.wire);
          expect(File(finalPath).lengthSync(), 0);
          // 人工移走半成品后再显式恢复 → 从源/staging 重新发布成功。
          final moved = File(p.join(_currentCase.root.path, 'manual_$i.jpg'));
          File(finalPath).renameSync(moved.path);
          final third = await resumePixivLibraryMerge(options: _options());
          expect(third.success, isTrue, reason: 'point=${points[i]}: ${third.error}');
          expect(third.report!.items.single.state, MergeItemState.success);
        }
        expect(File(finalPath).existsSync(), isTrue);
        expect(File(finalPath).lengthSync(), greaterThan(0));
        expect(_idsIn(fx.target.root).where((x) => x == id), hasLength(1));
        expect(File(p.join(fx.source.root, 'img$i.jpg')).existsSync(), isFalse);
        expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(fx.target.root));
        expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
      }
    });
  });
  group('崩溃恢复：登记/封面/源清理/历史/切根', () {
    test('目标登记/封面/源隔离/删行/清理各点崩溃 → 恢复幂等完成（不重复 INSERT/不删重复）', () async {
      final points = <String>[
        'targetRegisterIntended',
        'targetRegister',
        'targetRegisterAfterInsert',
        'targetRegistered',
        'coverRegisterIntended',
        'coverRegistered',
        'sourceQuarantineIntended',
        'sourceQuarantineRenamed',
        'sourceQuarantined',
        'sourceRowDeleteIntended',
        'sourceRowDeletedInDb',
        'sourceRowDeleted',
        'sourceCleanupIntended',
        'sourceCleanupDone',
        'sourceCleaned',
      ];
      for (var i = 0; i < points.length; i++) {
        await _resetState();
        _caseCounter++;
        _currentCase = _Case(Directory(p.join(_workspace.path, 'case_$_caseCounter'))
          ..createSync(recursive: true));
        final id = 'pixiv97${10 + i}';
        final fx = await _singleMove(tag: 'sv$i', id: id, name: 'w$i');
        final fp = await _fingerprint(fx);
        _crashAt('item:${fx.itemKey}:${points[i]}');
        await expectLater(_start(fx, expectedFingerprint: fp),
            throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
        debugPixivLibraryMergeStageHook = null;
        await _restart();
        final resumed = await resumePixivLibraryMerge(options: _options());
        expect(resumed.success, isTrue,
            reason: 'point=${points[i]}: ${resumed.error}');
        expect(resumed.report!.items.single.state, MergeItemState.success);
        expect(_idsIn(fx.target.root).where((x) => x == id), hasLength(1));
        expect(_idsIn(fx.source.root).contains(id), isFalse);
        expect(Directory(p.join(fx.source.root, 'w$i')).existsSync(), isFalse);
        expect(File(p.join(fx.target.root, 'w$i', '001.jpg')).existsSync(), isTrue);
        expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(fx.target.root));
        expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
      }
    });

    test('历史阶段失败：备份保留、barrier writer 不释放；显式恢复复用备份后切根', () async {
      final source = _currentCase.newLibrary('hist_src');
      final target = _currentCase.newLibrary('hist_tgt');
      await source.initialize();
      await target.initialize();
      await _addWork(source.folder('root'),
          id: 'pixiv9701', name: 'histwork', form: 'dir', content: 'h');
      final srcLib = source.folder('root').libraryId;
      final tgtLib = target.folder('root').libraryId;
      final oldTarget = 'local_download::pixiv_folder::$srcLib::root::pixiv9701';
      final newTarget = 'local_download::pixiv_folder::$tgtLib::root::pixiv9701';
      _writeHistoryDb(oldTarget: oldTarget, withFavorites: true);
      appdata.settings[pixivDownloadDirSettingIndex] = source.root;
      await _installStartup();
      final fx = _MiniFixture(source, target, 'pixiv9701', 'histwork', 'dir');
      final fp = await _fingerprint(fx);
      final store = MergeJournalStore.forDataPath(App.dataPath);

      debugPixivLibraryMergeStageHook = (stage) {
        if (stage == 'history.e:backupsComplete') {
          throw StateError('injected history failure');
        }
      };
      final result = await _start(fx, expectedFingerprint: fp);
      debugPixivLibraryMergeStageHook = null;
      expect(result.success, isFalse);
      expect(result.partial, isTrue);
      expect(result.report!.summary.movedCount, 1);
      expect(result.report!.phase, MergePhase.failed);
      expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(source.root));
      expect(residualPixivRootsSnapshot(), isEmpty);
      final journal = _journalNow()!;
      expect(journal.guards['historyBarrierArmed'], isTrue);
      expect(journal.extra['historyCompleted'], isNot(true));
      expect(journal.history.backups, isNotEmpty);
      final backups = journal.history.backups
          .where((b) => b.backupComplete && b.fileName.isNotEmpty)
          .toList();
      expect(backups, isNotEmpty);
      for (final backup in backups) {
        final path = p.join(store.historyBackupDirFor(journal.mergeId),
            backup.fileName);
        expect(File(path).existsSync(), isTrue);
      }
      final backupDir = Directory(store.historyBackupDirFor(journal.mergeId));
      final backupFilesBefore = backupDir
          .listSync(followLinks: false)
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .toList()
        ..sort();
      // 历史阶段失败：barrier writer 仍持有（不释放、不自动重试）；历史库尚未改。
      expect(HistoryWriteBarrier.instance.isWriterHeld, isTrue);
      expect(HistoryWriteBarrier.instance.writerMergeId, journal.mergeId);
      final historyDbBefore =
          sqlite3.open(p.join(App.dataPath, 'history.db'), mode: OpenMode.readOnly);
      try {
        final oldRows = historyDbBefore.select(
            'SELECT * FROM history WHERE target=?', <Object?>[oldTarget]);
        expect(oldRows, hasLength(1));
        expect(historyDbBefore.select(
                'SELECT * FROM history WHERE target=?', <Object?>[newTarget]),
            isEmpty);
      } finally {
        historyDbBefore.dispose();
      }
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
      expect(_idsIn(fx.target.root).contains('pixiv9701'), isTrue);
      expect(_idsIn(fx.source.root).contains('pixiv9701'), isFalse);

      // 不重建内存态（同进程显式恢复）：复用 writer 与有效备份，不重复 VACUUM。
      final resumed = await resumePixivLibraryMerge(options: _options());
      expect(resumed.success, isTrue, reason: resumed.error);
      expect(resumed.report!.summary.movedCount, 1);
      expect(resumed.report!.phase, MergePhase.completed);
      final backupFilesAfter = backupDir
          .listSync(followLinks: false)
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .toList()
        ..sort();
      expect(backupFilesAfter, backupFilesBefore);
      expect(
          resumed.report!.history.backups.any((b) => b.reusedBackupFile), isTrue);
      expect(HistoryWriteBarrier.instance.isIdle, isTrue);
      expect(HistoryTargetAliasRegistry.instance.directTargetOf(oldTarget),
          newTarget);
      final historyDbAfter =
          sqlite3.open(p.join(App.dataPath, 'history.db'), mode: OpenMode.readOnly);
      try {
        expect(
            historyDbAfter.select(
                'SELECT * FROM history WHERE target=?', <Object?>[oldTarget]),
            isEmpty);
        final row = historyDbAfter
            .select('SELECT * FROM history WHERE target=?', <Object?>[newTarget])
            .single;
        expect(row['type'], 6);
        expect(row['readEpisode'], '1,2,5');
        expect(row['ep'], 12);
        expect(row['page'], 3);
        expect(row['max_page'], 30);
        // image_favorites 只读审计：原行保留。
        expect(
            historyDbAfter.select('SELECT count(*) AS n FROM image_favorites')
                .single['n'],
            1);
      } finally {
        historyDbAfter.dispose();
      }
      expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(target.root));
      expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    });

    test('history:completed 后崩溃 → 重启后跳过历史（不重复改）直接切根完成', () async {
      final source = _currentCase.newLibrary('hist2_src');
      final target = _currentCase.newLibrary('hist2_tgt');
      await source.initialize();
      await target.initialize();
      await _addWork(source.folder('root'),
          id: 'pixiv9751', name: 'histwork2', form: 'dir', content: 'h2');
      final srcLib = source.folder('root').libraryId;
      final tgtLib = target.folder('root').libraryId;
      final oldTarget =
          'local_download::pixiv_folder::$srcLib::root::pixiv9751';
      final newTarget =
          'local_download::pixiv_folder::$tgtLib::root::pixiv9751';
      _writeHistoryDb(oldTarget: oldTarget);
      appdata.settings[pixivDownloadDirSettingIndex] = source.root;
      await _installStartup();
      final fx = _MiniFixture(source, target, 'pixiv9751', 'histwork2', 'dir');
      final fp = await _fingerprint(fx);
      _crashAt('history:completed');
      await expectLater(_start(fx, expectedFingerprint: fp),
          throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
      debugPixivLibraryMergeStageHook = null;
      final crashedJournal = _journalNow()!;
      expect(crashedJournal.extra['historyCompleted'], isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(source.root));
      await _restart();
      final resumed = await resumePixivLibraryMerge(options: _options());
      expect(resumed.success, isTrue, reason: resumed.error);
      expect(resumed.report!.history.aliasMappings, isNotEmpty);
      expect(resumed.report!.history.barrierReleased, isTrue);
      final db = sqlite3.open(p.join(App.dataPath, 'history.db'), mode: OpenMode.readOnly);
      try {
        expect(db.select('SELECT 1 FROM history WHERE target=?', <Object?>[oldTarget]),
            isEmpty);
        expect(db.select('SELECT 1 FROM history WHERE target=?', <Object?>[newTarget]),
            hasLength(1));
        expect(db.select('SELECT 1 FROM history WHERE target=?', <Object?>[oldTarget]),
            isEmpty);
      } finally {
        db.dispose();
      }
      expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(target.root));
      expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    });

    test('切根/alias/报告/归档/清 journal 各点崩溃 → 重启恢复完成或成功后 noop', () async {
      final points = <String>[
        'cutover:intended',
        'cutover:locationsWritten',
        'cutover:settingsWritten',
        'cutover:done',
        'cutover:aliasRegistered',
        'cutover:barrierReleased',
        'report:written:final',
        'journal:archived',
        'journal:cleared',
      ];
      for (var i = 0; i < points.length; i++) {
        await _resetState();
        _caseCounter++;
        _currentCase = _Case(Directory(p.join(_workspace.path, 'case_$_caseCounter'))
          ..createSync(recursive: true));
        final id = 'pixiv98${10 + i}';
        final fx = await _singleMove(tag: 'cut$i', id: id, name: 'cut$i');
        final fp = await _fingerprint(fx);
        _crashAt(points[i]);
        await expectLater(_start(fx, expectedFingerprint: fp),
            throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
        debugPixivLibraryMergeStageHook = null;
        expect(File(p.join(fx.target.root, 'cut$i', '001.jpg')).existsSync(), isTrue);
        await _restart();
        final resumed = await resumePixivLibraryMerge(options: _options());
        if (points[i] == 'journal:cleared') {
          // 成功删除 journal 后崩溃：重启后启动正常、报告在、无 pending；resume noop。
          expect(resumed.noop, isTrue);
          expect(resumed.success, isFalse);
        } else {
          expect(resumed.success, isTrue,
              reason: 'point=${points[i]}: ${resumed.error}');
        }
        expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
        expect(appdata.settings[pixivDownloadDirSettingIndex], p.normalize(fx.target.root));
        expect(File(p.join(fx.target.root, 'cut$i', '001.jpg')).existsSync(), isTrue);
        expect(Directory(p.join(fx.source.root, 'cut$i')).existsSync(), isFalse);
        expect(_idsIn(fx.target.root).where((x) => x == id), hasLength(1));
        final reports = readPixivLibraryMergeReports(options: _options());
        expect(reports, hasLength(1));
        expect(reports.single.isValid, isTrue);
        expect(reports.single.report!.phase, MergePhase.completed);
        expect(reports.single.report!.partial, isFalse);
        // 成功后的 archive/report 至少保留；再次 resume 是 noop（journal 已清）。
        final again = await resumePixivLibraryMerge(options: _options());
        expect(again.noop, isTrue);
      }
    });

    test('恢复前环境变化（设置根被改）→ 写 partial 报告/blockers，不写目标、不切根', () async {
      final fx = await _singleMove(tag: 'envchange');
      final fp = await _fingerprint(fx);
      _crashAt('item:${fx.itemKey}:stagingCopied');
      await expectLater(_start(fx, expectedFingerprint: fp),
          throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
      debugPixivLibraryMergeStageHook = null;
      // 用户在别处改了 Pixiv 根（不是当前 journal 源）→ 恢复必须停止。
      appdata.settings[pixivDownloadDirSettingIndex] = fx.target.root;
      await _restart();
      final resumed = await resumePixivLibraryMerge(options: _options());
      expect(resumed.success, isFalse);
      expect(resumed.partial, isTrue);
      final report = resumed.report!;
      expect(report.phase, MergePhase.failed);
      expect(report.blockers.any((b) => b.code == 'sourceNotCurrentRoot'), isTrue);
      expect(report.currentRoot, p.normalize(fx.target.root)); // settings 实际值
      expect(_idsIn(fx.target.root).contains(fx.id), isFalse);
      expect(Directory(p.join(fx.source.root, 'work')).existsSync(), isTrue);
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
      final journal = _journalNow()!;
      expect(journal.partial, isTrue);
      expect(journal.stopRequested, isFalse);
      expect(residualPixivRootsSnapshot(), isEmpty);
      expect(HistoryWriteBarrier.instance.isBusy, isFalse);
    });

    test('损坏 journal：不删除、不写；resume/abandon 拒绝；启动 barrier 保守阻断', () async {
      final store = MergeJournalStore.forDataPath(App.dataPath);
      Directory(p.dirname(store.journalPath)).createSync(recursive: true);
      const garbage = '{not-json';
      File(store.journalPath).writeAsStringSync(garbage, flush: true);
      await _installStartup();
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
      expect(readPixivLibraryMergeJournalStatus(options: _options()).isCorrupt,
          isTrue);
      expect(PixivLibraryMergeGate.instance.hasCorruptJournal, isTrue);
      await expectLater(
          resumePixivLibraryMerge(options: _options()), throwsA(isA<StateError>()));
      await expectLater(abandonPixivLibraryMergeBeforeTargetWrite(),
          throwsA(isA<StateError>()));
      expect(File(store.journalPath).readAsStringSync(), garbage);
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
    });
  });

  group('G4 must-fix 回归', () {
    test('文件夹创建失败（预占同名有效 DB 的外来目录）→ 项 failed 留源、零写入、不切根；移除占用后恢复成功', () async {
      final source = _currentCase.newLibrary('g4_folder_src');
      final target = _currentCase.newLibrary('g4_folder_tgt');
      await source.initialize();
      await target.initialize();
      final sf = await source.createFolder('已占夹');
      await _addWork(sf,
          id: 'pixiv9601', name: 'work', form: 'dir', content: 's');
      appdata.settings[pixivDownloadDirSettingIndex] = source.root;
      await _installStartup();
      final pre = await preflightPixivLibraryMerge(
        from: source.root,
        to: target.root,
        options: _options(),
      );
      expect(pre.blockers, isEmpty);
      final planned =
          pre.folders.singleWhere((f) => f.sourceFolderId == sf.id);
      final occupiedName = planned.targetName;
      final occupiedPath = p.join(target.root, occupiedName);
      expect(Directory(occupiedPath).existsSync(), isFalse);
      var injected = false;
      String? foreignDigestBefore;
      debugPixivLibraryMergeStageHook = (stage) {
        if (!injected && stage == 'journal:targetWritesStarted') {
          injected = true;
          final dir = Directory(occupiedPath)..createSync(recursive: true);
          File(p.join(dir.path, 'foreign.txt'))
              .writeAsStringSync('external', flush: true);
          final db = sqlite3.open(p.join(dir.path, 'download.db'));
          try {
            db.execute('CREATE TABLE download (id TEXT PRIMARY KEY, title TEXT, '
                'subtitle TEXT, time INT, directory TEXT, size REAL, json TEXT)');
            db.execute('CREATE TABLE pixiv_folder_identity '
                '(library_id TEXT, folder_id TEXT)');
            db.execute(
                "INSERT INTO download VALUES('foreign-row','foreign','',1,'foreign-dir',0,'{}')");
            db.execute(
                "INSERT INTO pixiv_folder_identity VALUES('foreign-lib','foreign-folder')");
          } finally {
            db.dispose();
          }
          foreignDigestBefore = _treeFingerprint(occupiedPath);
        }
      };
      final result = await startPixivLibraryMerge(
        from: source.root,
        to: target.root,
        expectedFingerprint: pre.fingerprint,
        options: _options(),
      );
      debugPixivLibraryMergeStageHook = null;
      expect(injected, isTrue);
      expect(result.success, isFalse);
      expect(result.partial, isTrue);
      final item = result.report!.items.single;
      expect(item.state, MergeItemState.failed);
      expect(item.failedReason, MergeReasonCode.targetRowRegisterFailed.wire);
      expect(item.reasonMessage, contains('目标新文件夹不可用'));
      expect(item.reasonMessage, contains(occupiedName));
      final folderAfter = result.report!.folders
          .singleWhere((f) => f.sourceFolderId == sf.id);
      expect(folderAfter.state, MergeFolderState.failed);
      expect(folderAfter.error, isNotNull);
      expect(result.report!.errors.join('\n'), contains('创建失败'));
      final foreignDigest = _treeFingerprint(occupiedPath);
      expect(foreignDigestBefore, isNotNull);
      expect(foreignDigest, foreignDigestBefore);
      expect(_idsIn(target.root).contains('pixiv9601'), isFalse);
      expect(
          Directory(p.join(
                  occupiedPath, '.pixiv_merge_staging_${result.mergeId}'))
              .existsSync(),
          isFalse);
      expect(File(p.join(occupiedPath, 'download.db')).existsSync(), isTrue);
      expect(_idsIn(occupiedPath).contains('foreign-row'), isTrue);
      // 源行/源实体保留；未切根。
      expect(File(p.join(sf.path, 'work', '001.jpg')).existsSync(), isTrue);
      expect(_idsIn(sf.path).contains('pixiv9601'), isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(source.root));
      expect(residualPixivRootsSnapshot(), isEmpty);
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);

      // 外来目录仍在时再次显式恢复：仍不得写入/删源/切根。
      final second = await resumePixivLibraryMerge(options: _options());
      expect(second.success, isFalse);
      expect(second.partial, isTrue);
      expect(second.report!.items.single.state, MergeItemState.failed);
      expect(second.report!.items.single.failedReason,
          MergeReasonCode.targetRowRegisterFailed.wire);
      expect(_treeFingerprint(occupiedPath), foreignDigest);
      expect(_idsIn(target.root).contains('pixiv9601'), isFalse);
      expect(File(p.join(sf.path, 'work', '001.jpg')).existsSync(), isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(source.root));
      expect(residualPixivRootsSnapshot(), isEmpty);
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);

      // 用户移走占用目录后显式恢复 → 新建目标夹、迁移该项并切根。
      Directory(occupiedPath).deleteSync(recursive: true);
      final third = await resumePixivLibraryMerge(options: _options());
      expect(third.success, isTrue, reason: third.error);
      final targetFolder = p.join(target.root, occupiedName);
      expect(File(p.join(targetFolder, 'work', '001.jpg')).existsSync(), isTrue);
      expect(File(p.join(sf.path, 'work')).existsSync(), isFalse);
      expect(_idsIn(targetFolder).contains('pixiv9601'), isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(target.root));
      expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    });

    test('切根前逐项重验：目标实体/目标行/封面 owner 被外部篡改 → 项 failed、不 history/cutover；修复后可恢复成功', () async {
      final kinds = <String>['entity', 'row', 'cover'];
      for (var i = 0; i < kinds.length; i++) {
        await _resetState();
        _caseCounter++;
        _currentCase = _Case(
            Directory(p.join(_workspace.path, 'case_$_caseCounter'))
              ..createSync(recursive: true));
        final id = 'pixiv91${10 + i}';
        final fx = await _singleMove(tag: 'preverify$i', id: id, name: 'pv$i');
        final fp = await _fingerprint(fx);
        _crashAt('item:${fx.itemKey}:sourceCleaned');
        await expectLater(_start(fx, expectedFingerprint: fp),
            throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
        debugPixivLibraryMergeStageHook = null;
        expect(_idsIn(fx.target.root).where((x) => x == id), hasLength(1));
        expect(Directory(p.join(fx.source.root, 'pv$i')).existsSync(), isFalse);
        final targetPath = p.join(fx.target.root, 'pv$i');
        final kind = kinds[i];
        final originalCover = File(p.join(targetPath, '001.jpg')).readAsBytesSync();
        if (kind == 'entity') {
          File(p.join(targetPath, '001.jpg'))
              .writeAsBytesSync(<int>[...originalCover, 9], flush: true);
        } else if (kind == 'row') {
          final db = sqlite3.open(p.join(fx.target.root, 'download.db'));
          try {
            db.execute('UPDATE download SET title=? WHERE id=?',
                <Object?>['tampered-row-title', id]);
          } finally {
            db.dispose();
          }
        } else {
          // 外部删掉封面持久 owner 定位（local_displays）→ 实际读回失败。
          final idDbPath =
              p.join(App.dataPath, 'cover_lifecycle', 'local_identities.db');
          final db = sqlite3.open(idDbPath);
          try {
            expect(
                db
                    .select('SELECT count(*) AS n FROM local_displays')
                    .single['n'],
                greaterThan(0));
            db.execute('DELETE FROM local_displays');
          } finally {
            db.dispose();
          }
        }
        await _restart();
        final res = await resumePixivLibraryMerge(options: _options());
        expect(res.success, isFalse, reason: 'kind=$kind');
        expect(res.partial, isTrue);
        final item = res.report!.items.single;
        expect(item.state, MergeItemState.failed, reason: 'kind=$kind');
        expect(item.stage, MergeItemStage.sourceCleaned);
        expect(
            item.failedReason,
            kind == 'cover'
                ? MergeReasonCode.targetCoverRegistrationFailed.wire
                : MergeReasonCode.targetRowBroken.wire);
        expect(item.reasonMessage, contains('切根前逐项重验失败'));
        expect(item.reasonMessage, contains('不能自动回滚'));
        expect(res.report!.errors.join('\n'), contains('切根前逐项重验失败'));
        expect(res.report!.phase, MergePhase.failed);
        expect(appdata.settings[pixivDownloadDirSettingIndex],
            p.normalize(fx.source.root));
        expect(residualPixivRootsSnapshot(), isEmpty);
        expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
        final journal = _journalNow()!;
        expect(journal.extra['historyCompleted'], isNot(true));
        expect(journal.cutover['intended'], isNot(true));
        expect(journal.history.backups, isEmpty);
        expect(res.report!.history.barrierReleased, isFalse);
        if (kind == 'entity') {
          expect(File(p.join(targetPath, '001.jpg')).lengthSync(),
              originalCover.length + 1);
        } else if (kind == 'row') {
          final db = sqlite3.open(p.join(fx.target.root, 'download.db'),
              mode: OpenMode.readOnly);
          try {
            expect(
                db.select('SELECT title FROM download WHERE id=?', <Object?>[id])
                    .single['title'],
                'tampered-row-title');
          } finally {
            db.dispose();
          }
        } else {
          final db = sqlite3.open(
              p.join(App.dataPath, 'cover_lifecycle', 'local_identities.db'),
              mode: OpenMode.readOnly);
          try {
            expect(
                db.select('SELECT count(*) AS n FROM local_displays').single['n'],
                0);
          } finally {
            db.dispose();
          }
        }
        // 修复被篡改的目标实体/行后再次显式恢复：重新认作 success 并完成切根；
        // 封面被删的用例需重新登记（属于人工修复）这里只验证前两类自动重验。
        if (kind == 'entity') {
          File(p.join(targetPath, '001.jpg'))
              .writeAsBytesSync(originalCover, flush: true);
        } else if (kind == 'row') {
          final db = sqlite3.open(p.join(fx.target.root, 'download.db'));
          try {
            db.execute('UPDATE download SET title=? WHERE id=?',
                <Object?>['作品$id', id]);
          } finally {
            db.dispose();
          }
        }
        if (kind != 'cover') {
          final repaired = await resumePixivLibraryMerge(options: _options());
          expect(repaired.success, isTrue,
              reason: 'repair $kind: ${repaired.error}');
          expect(repaired.report!.items.single.state, MergeItemState.success);
          expect(appdata.settings[pixivDownloadDirSettingIndex],
              p.normalize(fx.target.root));
          expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
        }
      }
    });

    test('coverRegistered 后崩溃再篡改目标实体/行/封面 → 恢复在源清理前失败、源仍保留、不进 history/cutover', () async {
      for (var i = 0; i < 3; i++) {
        await _resetState();
        _caseCounter++;
        _currentCase = _Case(
            Directory(p.join(_workspace.path, 'case_$_caseCounter'))
              ..createSync(recursive: true));
        final id = 'pixiv91${20 + i}';
        final fx = await _singleMove(tag: 'coverTamper$i', id: id, name: 'ct$i');
        final fp = await _fingerprint(fx);
        _crashAt('item:${fx.itemKey}:coverRegistered');
        await expectLater(_start(fx, expectedFingerprint: fp),
            throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
        debugPixivLibraryMergeStageHook = null;
        expect(File(p.join(fx.source.root, 'ct$i', '001.jpg')).existsSync(), isTrue);
        expect(_idsIn(fx.source.root).contains(id), isTrue);
        if (i == 0) {
          File(p.join(fx.target.root, 'ct0', '001.jpg'))
              .writeAsBytesSync(<int>[1, 2, 3], flush: true);
        } else if (i == 1) {
          final db = sqlite3.open(p.join(fx.target.root, 'download.db'));
          try {
            db.execute('UPDATE download SET title=? WHERE id=?',
                <Object?>['tampered-after-cover', id]);
          } finally {
            db.dispose();
          }
        } else {
          final db = sqlite3.open(
              p.join(App.dataPath, 'cover_lifecycle', 'local_identities.db'));
          try {
            db.execute('DELETE FROM local_displays');
          } finally {
            db.dispose();
          }
        }
        await _restart();
        final res = await resumePixivLibraryMerge(options: _options());
        expect(res.success, isFalse, reason: 'kind=$i');
        expect(res.partial, isTrue);
        final item = res.report!.items.single;
        expect(item.state, MergeItemState.failed);
        expect(
            item.failedReason,
            i == 2
                ? MergeReasonCode.targetCoverRegistrationFailed.wire
                : MergeReasonCode.targetRowBroken.wire);
        // 源清理前就失败：源行/源实体/隔离均未动；未进 history/cutover。
        expect(File(p.join(fx.source.root, 'ct$i', '001.jpg')).existsSync(), isTrue);
        expect(_idsIn(fx.source.root).contains(id), isTrue);
        expect(appdata.settings[pixivDownloadDirSettingIndex],
            p.normalize(fx.source.root));
        expect(residualPixivRootsSnapshot(), isEmpty);
        expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
        final journal = _journalNow()!;
        expect(journal.extra['historyCompleted'], isNot(true));
        expect(journal.history.backups, isEmpty);
      }
    });

    test('源隔离文件容器：create 后崩溃/rename 失败可恢复；容器外来内容不覆盖不删并报告', () async {
      // (a) 容器 create 后、rename 前崩溃。
      var fx = await _singleMove(
          tag: 'qcCrash', id: 'pixiv9101', name: 'img9101.jpg', form: 'image');
      var fp = await _fingerprint(fx);
      _crashAt('item:${fx.itemKey}:sourceQuarantineContainerCreated');
      await expectLater(_start(fx, expectedFingerprint: fp),
          throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
      debugPixivLibraryMergeStageHook = null;
      var journal = _journalNow()!;
      final container1 = p.join(fx.source.root,
          '.pixiv_merge_removed_${journal.mergeId}', fx.id);
      expect(Directory(container1).existsSync(), isTrue);
      expect(Directory(container1).listSync(followLinks: false), isEmpty);
      expect(File(p.join(fx.source.root, 'img9101.jpg')).existsSync(), isTrue);
      expect(journal.items.single.stage, MergeItemStage.sourceQuarantineIntended);
      final qrec1 = (journal.ownedPaths['quarantines'] as List)
          .cast<Map>()
          .singleWhere((r) => r['itemKey'] == fx.itemKey);
      expect(p.equals((qrec1['container'] as String?) ?? '', container1), isTrue);
      await _restart();
      var res = await resumePixivLibraryMerge(options: _options());
      expect(res.success, isTrue, reason: res.error);
      expect(File(p.join(fx.source.root, 'img9101.jpg')).existsSync(), isFalse);
      expect(Directory(container1).existsSync(), isFalse);
      expect(File(p.join(fx.target.root, 'img9101.jpg')).existsSync(), isTrue);

      // (b) 容器 create 后 rename 抛 IO 异常 → failed 可重试；恢复继续成功。
      await _resetState();
      _caseCounter++;
      _currentCase = _Case(
          Directory(p.join(_workspace.path, 'case_$_caseCounter'))
            ..createSync(recursive: true));
      fx = await _singleMove(
          tag: 'qcRenameFail',
          id: 'pixiv9102',
          name: 'img9102.jpg',
          form: 'image');
      fp = await _fingerprint(fx);
      var thrown = false;
      debugPixivLibraryMergeStageHook = (stage) {
        if (!thrown && stage == 'item:${fx.itemKey}:sourceQuarantineBeforeRename') {
          thrown = true;
          throw const FileSystemException(
              'injected source quarantine rename failure');
        }
      };
      res = await _start(fx, expectedFingerprint: fp);
      debugPixivLibraryMergeStageHook = null;
      expect(thrown, isTrue);
      expect(res.success, isFalse);
      expect(res.partial, isTrue);
      final failed = res.report!.items.single;
      expect(failed.state, MergeItemState.failed);
      expect(failed.failedReason, MergeReasonCode.sourceChanged.wire);
      expect(failed.retryable, isTrue);
      expect(failed.stage, MergeItemStage.sourceQuarantineIntended);
      journal = _journalNow()!;
      final container2 = p.join(fx.source.root,
          '.pixiv_merge_removed_${journal.mergeId}', fx.id);
      expect(Directory(container2).existsSync(), isTrue);
      expect(Directory(container2).listSync(followLinks: false), isEmpty);
      expect(File(p.join(fx.source.root, 'img9102.jpg')).existsSync(), isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(fx.source.root));
      res = await resumePixivLibraryMerge(options: _options());
      expect(res.success, isTrue, reason: res.error);
      expect(File(p.join(fx.target.root, 'img9102.jpg')).existsSync(), isTrue);

      // (c) 容器里出现外来内容 → 保守失败：不覆盖/不删外部/不删源/不切根。
      await _resetState();
      _caseCounter++;
      _currentCase = _Case(
          Directory(p.join(_workspace.path, 'case_$_caseCounter'))
            ..createSync(recursive: true));
      fx = await _singleMove(
          tag: 'qcForeign',
          id: 'pixiv9103',
          name: 'img9103.jpg',
          form: 'image');
      fp = await _fingerprint(fx);
      _crashAt('item:${fx.itemKey}:sourceQuarantineContainerCreated');
      await expectLater(_start(fx, expectedFingerprint: fp),
          throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
      debugPixivLibraryMergeStageHook = null;
      journal = _journalNow()!;
      final container3 = p.join(fx.source.root,
          '.pixiv_merge_removed_${journal.mergeId}', fx.id);
      final foreign = File(p.join(container3, 'foreign.txt'))
        ..writeAsStringSync('foreign-content', flush: true);
      await _restart();
      res = await resumePixivLibraryMerge(options: _options());
      expect(res.success, isFalse);
      expect(res.partial, isTrue);
      final blocked = res.report!.items.single;
      expect(blocked.state, MergeItemState.failed);
      expect(blocked.failedReason, MergeReasonCode.sourceChanged.wire);
      expect(blocked.reasonMessage, contains('非预期'));
      expect(blocked.retryable, isFalse);
      expect(foreign.existsSync(), isTrue);
      expect(foreign.readAsStringSync(), 'foreign-content');
      expect(File(p.join(fx.source.root, 'img9103.jpg')).existsSync(), isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(fx.source.root));
      expect(residualPixivRootsSnapshot(), isEmpty);
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
      // 用户移走外来内容后显式恢复 → 空容器允许继续 rename，完成。
      foreign.deleteSync();
      res = await resumePixivLibraryMerge(options: _options());
      expect(res.success, isTrue, reason: res.error);
      expect(File(p.join(fx.target.root, 'img9103.jpg')).existsSync(), isTrue);
      expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    });

    test('probe：create 后 state 前崩溃（空文件）可恢复；created 后内容被外部替换则不删/不发布并报告，修复后可恢复', () async {
      // (a) create 成功、state/marker 落盘前崩溃 → 留下空文件 + pending 记录。
      var fx = await _singleMove(tag: 'probePending', id: 'pixiv9151', name: 'pp1');
      var fp = await _fingerprint(fx);
      _crashAt('probe:createPending:source');
      await expectLater(_start(fx, expectedFingerprint: fp),
          throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
      debugPixivLibraryMergeStageHook = null;
      var journal = _journalNow()!;
      var probeRecord = (journal.ownedPaths['probes'] as List)
          .cast<Map>()
          .singleWhere((r) => r['side'] == 'source');
      final probePath1 = probeRecord['path'] as String;
      expect(probeRecord['state'], 'pending');
      expect(File(probePath1).existsSync(), isTrue);
      expect(File(probePath1).lengthSync(), 0);
      await _restart();
      var res = await resumePixivLibraryMerge(options: _options());
      expect(res.success, isTrue, reason: res.error);
      expect(File(probePath1).existsSync(), isFalse);
      expect(File(p.join(fx.target.root, 'pp1', '001.jpg')).existsSync(), isTrue);

      // (b) created/标记落盘后内容被外部改写 → 不删除该文件、不继续发布。
      await _resetState();
      _caseCounter++;
      _currentCase = _Case(
          Directory(p.join(_workspace.path, 'case_$_caseCounter'))
            ..createSync(recursive: true));
      fx = await _singleMove(tag: 'probeCreated', id: 'pixiv9152', name: 'pp2');
      fp = await _fingerprint(fx);
      _crashAt('probe:created:source');
      await expectLater(_start(fx, expectedFingerprint: fp),
          throwsA(isA<PixivLibraryMergeSimulatedCrash>()));
      debugPixivLibraryMergeStageHook = null;
      journal = _journalNow()!;
      probeRecord = (journal.ownedPaths['probes'] as List)
          .cast<Map>()
          .singleWhere((r) => r['side'] == 'source');
      final probePath2 = probeRecord['path'] as String;
      expect(probeRecord['state'], 'created');
      final marker = 'picakeep-merge-probe:${journal.mergeId}:source';
      expect(File(probePath2).readAsStringSync(), marker);
      File(probePath2).writeAsStringSync('foreign-probe-content', flush: true);
      await _restart();
      res = await resumePixivLibraryMerge(options: _options());
      expect(res.success, isFalse);
      expect(res.partial, isTrue);
      expect(File(probePath2).existsSync(), isTrue);
      expect(File(probePath2).readAsStringSync(), 'foreign-probe-content');
      expect(res.report!.errors.join('\n'), contains('探针'));
      expect(Directory(p.join(fx.target.root, 'pp2')).existsSync(), isFalse);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(fx.source.root));
      expect(residualPixivRootsSnapshot(), isEmpty);
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
      // 维护者恢复标记内容后再次显式恢复 → 自有 probe 清理并完成。
      File(probePath2).writeAsStringSync(marker, flush: true);
      res = await resumePixivLibraryMerge(options: _options());
      expect(res.success, isTrue, reason: res.error);
      expect(File(probePath2).existsSync(), isFalse);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(fx.target.root));
      expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    });

    test('源行快照不一致还原后回退隔离阶段：不在源实体留在原路径时删行成功；行恢复后重新隔离再完成', () async {
      final fx = await _singleMove(tag: 'restoreStage', id: 'pixiv9201', name: 'restwork');
      final fp = await _fingerprint(fx);
      var tampered = false;
      debugPixivLibraryMergeStageHook = (stage) {
        if (!tampered && stage == 'item:${fx.itemKey}:coverRegistered') {
          tampered = true;
          final db = sqlite3.open(p.join(fx.source.root, 'download.db'));
          try {
            db.execute('UPDATE download SET title=? WHERE id=?',
                <Object?>['changed-by-external', fx.id]);
          } finally {
            db.dispose();
          }
        }
      };
      final result = await _start(fx, expectedFingerprint: fp);
      debugPixivLibraryMergeStageHook = null;
      expect(tampered, isTrue);
      expect(result.success, isFalse);
      expect(result.partial, isTrue);
      final item = result.report!.items.single;
      expect(item.state, MergeItemState.failed);
      expect(item.failedReason, MergeReasonCode.sourceChanged.wire);
      expect(item.stage, MergeItemStage.sourceQuarantineIntended);
      // 还原成功：源实体回到原路径、源行仍在（改过的 title），目标已提交不回滚。
      expect(Directory(p.join(fx.source.root, 'restwork')).existsSync(), isTrue);
      expect(File(p.join(fx.source.root, 'restwork', '001.jpg')).existsSync(), isTrue);
      expect(_idsIn(fx.source.root).contains('pixiv9201'), isTrue);
      expect(File(p.join(fx.target.root, 'restwork', '001.jpg')).existsSync(), isTrue);
      expect(_idsIn(fx.target.root).contains('pixiv9201'), isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(fx.source.root));
      expect(residualPixivRootsSnapshot(), isEmpty);
      expect(hasPendingPixivLibraryMerge(options: _options()), isTrue);
      // 外部把源行恢复成原快照（旧实现会在源实体仍位于原路径时删行而假成功）。
      final snapshot = _journalNow()!.items.single.sourceRow!;
      final srcDb = sqlite3.open(p.join(fx.source.root, 'download.db'));
      try {
        srcDb.execute(
          'UPDATE download SET title=?,subtitle=?,time=?,directory=?,size=?,json=? WHERE id=?',
          <Object?>[
            snapshot.title,
            snapshot.subtitle,
            snapshot.time,
            snapshot.directory,
            snapshot.size,
            snapshot.json,
            snapshot.id,
          ],
        );
      } finally {
        srcDb.dispose();
      }
      final resumed = await resumePixivLibraryMerge(options: _options());
      expect(resumed.success, isTrue, reason: resumed.error);
      expect(Directory(p.join(fx.source.root, 'restwork')).existsSync(), isFalse);
      expect(_idsIn(fx.source.root).contains('pixiv9201'), isFalse);
      expect(File(p.join(fx.target.root, 'restwork', '001.jpg')).existsSync(), isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(fx.target.root));
      expect(hasPendingPixivLibraryMerge(options: _options()), isFalse);
    });

    test('SF2：applySettings 临时文件落盘；写入失败→partial journal 保留→显式恢复成功并持久化', () async {
      final fx = await _singleMove(tag: 'settingsPersist', id: 'pixiv9301', name: 'spwork');
      final fp = await _fingerprint(fx);
      final settingsFile = File(p.join(_currentCase.root.path, 'settings_146.txt'));
      var calls = 0;
      var failFirst = true;
      Future<void> applySettings(String target) async {
        calls++;
        final staging = File('${settingsFile.path}.part');
        await staging.writeAsString(target, flush: true);
        if (failFirst) {
          failFirst = false;
          throw StateError('injected settings persistence failure');
        }
        await staging.rename(settingsFile.path);
        appdata.settings[pixivDownloadDirSettingIndex] = target;
      }
      final options = PixivLibraryMergeOptions(
        historyDataRoots: <String>[App.dataPath],
        appVersion: 'test',
        downloadTasks: const <PixivLibraryMergeTaskSnapshot>[],
        downloadMigrationLocked: false,
        migrationTaskRunning: false,
        spaceProbe: (_) async => 1 << 40,
        applySettings: applySettings,
      );
      final first = await _start(fx, expectedFingerprint: fp, options: options);
      expect(first.success, isFalse);
      expect(first.partial, isTrue);
      expect(calls, 1);
      expect(settingsFile.existsSync(), isFalse);
      expect(File('${settingsFile.path}.part').existsSync(), isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(fx.source.root));
      final journal = _journalNow()!;
      expect(journal.extra['historyCompleted'], isTrue);
      expect(journal.cutover['intended'], isTrue);
      expect(journal.cutover['locationsWritten'], isTrue);
      expect(journal.cutover['settingsWritten'], isNot(true));
      expect(journal.cutover['done'], isNot(true));
      // locations 已切（恢复依赖此顺序），settings 仍源 → 尚未切根完成。
      expect(residualPixivRootsSnapshot().any((r) => p.equals(r, fx.source.root)),
          isTrue);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(fx.source.root));
      expect(hasPendingPixivLibraryMerge(options: options), isTrue);
      expect(first.report!.phase, MergePhase.failed);
      expect(first.report!.errors.join('\n'), contains('settings'));
      expect(HistoryWriteBarrier.instance.isWriterHeld, isTrue);

      final second = await resumePixivLibraryMerge(options: options);
      expect(second.success, isTrue, reason: second.error);
      expect(calls, 2);
      expect(settingsFile.readAsStringSync(), p.normalize(fx.target.root));
      expect(File('${settingsFile.path}.part').existsSync(), isFalse);
      expect(appdata.settings[pixivDownloadDirSettingIndex],
          p.normalize(fx.target.root));
      expect(second.report!.phase, MergePhase.completed);
      expect(second.report!.history.barrierReleased, isTrue);
      expect(File(p.join(fx.target.root, 'spwork', '001.jpg')).existsSync(), isTrue);
      expect(hasPendingPixivLibraryMerge(options: options), isFalse);
    });
  });
}
