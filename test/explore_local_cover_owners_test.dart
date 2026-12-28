import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

enum _PauseAt { existence, sourceProbe }

/// 只暂停真实文件调用，不替换目录索引、封面解析器或账本。
final class _FileGate extends IOOverrides {
  _FileGate(this.path, this.pauseAt, {this.failExistence = false});

  final String path;
  final _PauseAt pauseAt;
  final bool failExistence;
  final entered = Completer<void>();
  final released = Completer<void>();

  Future<void> pause(_PauseAt point) async {
    if (point != pauseAt) return;
    if (!entered.isCompleted) entered.complete();
    await released.future;
  }

  void release() {
    if (!released.isCompleted) released.complete();
  }

  @override
  File createFile(String requestedPath) {
    final file = super.createFile(requestedPath);
    return p.equals(p.normalize(requestedPath), p.normalize(path))
        ? _ObservedFile(file, this)
        : file;
  }
}

class _ObservedFile implements File {
  _ObservedFile(this.file, this.gate);

  final File file;
  final _FileGate gate;

  @override
  String get path => file.path;

  @override
  Uri get uri => file.uri;

  @override
  File get absolute => file.absolute;

  @override
  Directory get parent => file.parent;

  @override
  Future<bool> exists() async {
    await gate.pause(_PauseAt.existence);
    if (gate.failExistence) {
      throw FileSystemException('测试中的真实路径暂不可读取', path);
    }
    return file.exists();
  }

  @override
  bool existsSync() => file.existsSync();

  @override
  Future<FileStat> stat() => file.stat();

  @override
  FileStat statSync() => file.statSync();

  @override
  Future<int> length() => file.length();

  @override
  Future<Uint8List> readAsBytes() => file.readAsBytes();

  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      file.openRead(start, end);

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _ObservedHandle(await file.open(mode: mode), gate);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('未预期的文件调用：${invocation.memberName}');
}

class _ObservedHandle implements RandomAccessFile {
  _ObservedHandle(this.file, this.gate);

  final RandomAccessFile file;
  final _FileGate gate;

  @override
  String get path => file.path;

  @override
  Future<Uint8List> read(int bytes) async {
    if (bytes == 32) await gate.pause(_PauseAt.sourceProbe);
    return file.read(bytes);
  }

  @override
  Future<RandomAccessFile> close() async {
    await file.close();
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('未预期的文件句柄调用：${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  final savedMode = managedDataSourceMode;
  final savedQuota = ImageDiskQuota.overrideForTesting;
  final savedOverrides = IOOverrides.current;
  final bytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
  late Directory workspace;
  late Directory caseRoot;
  late CoverLifecycleStore store;
  var serial = 0;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    SharedPreferences.setMockInitialValues({});
    workspace = await Directory.systemTemp.createTemp('explore_local_cover_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(
        dataPathOverride: p.join(workspace.path, 'app'),
        cachePathOverride: p.join(workspace.path, 'cache'));
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    setManagedDataRootOverride(workspace.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[originalDownloadDirSettingIndex] = '';
    appdata.settings[localComicPathsSettingIndex] = '[]';
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    store = await CoverLifecycleStore.forCurrentRoot();
  });

  setUp(() async {
    serial++;
    caseRoot = await workspace.createTemp('case_');
    final downloads =
        await Directory(p.join(caseRoot.path, 'downloads')).create();
    appdata.settings[22] = downloads.path;
    final db = sqlite3.open(p.join(downloads.path, 'download.db'));
    try {
      db.execute('CREATE TABLE download(id TEXT PRIMARY KEY,title TEXT,'
          'subtitle TEXT,time INT,directory TEXT,size REAL,json TEXT)');
    } finally {
      db.dispose();
    }
    App.notifyLocalDataChanged();
  });

  tearDown(() async {
    IOOverrides.global = savedOverrides;
    await flushWorkCoverPreparation();
    await flushLocalCoverOwnerPublications();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    LocalTrashStore.instance.dispose();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    PathProviderPlatform.instance = savedPaths;
    ImageDiskQuota.overrideForTesting = savedQuota;
    IOOverrides.global = savedOverrides;
    await workspace.delete(recursive: true);
  });

  CoverIdentity identity(String source, [int offset = 0]) =>
      CoverIdentity.fromSource(source, '${910000 + serial * 10 + offset}')!;

  CoverOwnerKind category(String source) => source == 'pixiv'
      ? CoverOwnerKind.illustrationExplore
      : CoverOwnerKind.comicExplore;

  Future<File> seedDownload(CoverIdentity work) async {
    final id = '${work.sourceKey}${work.workId}';
    final directory =
        await Directory(p.join(appdata.settings[22], id)).create();
    final cover =
        await File(p.join(directory.path, 'cover.png')).writeAsBytes(bytes);
    final db = sqlite3.open(p.join(appdata.settings[22], 'download.db'));
    try {
      db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
        id,
        '真实下载${work.workId}',
        '作者',
        1710000000000,
        id,
        1.0,
        jsonEncode(work.sourceKey == 'jm'
            ? {
                'comicId': work.workId,
                'name': '真实下载${work.workId}',
                'author': '作者',
                'cover': 'https://example.invalid/metadata.png',
                'downloadedChapters': [0],
                'epNames': ['第一章'],
              }
            : {
                'id': id,
                'name': '真实下载${work.workId}',
                'sourceKey': work.sourceKey,
                'comicId': work.workId,
                'cover': 'https://example.invalid/metadata.png',
                'downloadedEps': [0],
              }),
      ]);
    } finally {
      db.dispose();
    }
    await LocalLibraryManager().refresh();
    expect(LocalLibraryManager().findCachedById(id), isNotNull);
    return cover;
  }

  Future<List<CoverOwnerReference>> exploreReferences(
          CoverIdentity work) async =>
      (await store.inspect(work))
          ?.references
          .where((reference) => const [
                CoverOwnerKind.comicExplore,
                CoverOwnerKind.illustrationExplore
              ].contains(reference.kind))
          .toList() ??
      [];

  List<int> claimStates(CoverIdentity work, CoverOwnerKind kind) {
    final db = sqlite3.open(
        p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'),
        mode: OpenMode.readOnly);
    try {
      return db
          .select('SELECT active FROM cover_claims WHERE identity=? AND kind=?',
              [work.key, kind.name])
          .map((row) => row['active'] as int)
          .toList();
    } finally {
      db.dispose();
    }
  }

  Future<void> expectOriginal(
      ImageProvider<Object>? provider, File original) async {
    expect(provider, isA<FileImage>());
    expect(p.equals((provider as FileImage).file.path, original.path), isTrue);
    final result = await loadWorkCoverProvider(provider);
    expect(await result.stream.expand((chunk) => chunk).toList(), bytes);
    expect(await original.readAsBytes(), bytes);
  }

  Future<void> expectNoGeneratedCopies(CoverIdentity work) async {
    expect(await store.entitiesForWork(work), isEmpty);
    final db = sqlite3.open(
        p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'),
        mode: OpenMode.readOnly);
    try {
      expect(
          db
              .select('SELECT COUNT(*) AS count FROM cover_entities')
              .single['count'],
          0,
          reason: '原封面只登记来源与探索关联，不生成空实体或字节实体');
    } finally {
      db.dispose();
    }
    final copies = <String>[];
    for (final root in [App.dataPath, App.cachePath]) {
      if (!await Directory(root).exists()) continue;
      await for (final file
          in Directory(root).list(recursive: true, followLinks: false)) {
        if (file is File &&
            const ['.png', '.jpg', '.jpeg', '.webp']
                .contains(p.extension(file.path).toLowerCase())) {
          copies.add(file.path);
        }
      }
    }
    expect(copies, isEmpty, reason: '本地探索关联只登记属主，不另存原封面副本');
  }

  for (final source in ['jm', 'pixiv']) {
    test('$source 真实下载原封面命中catalog后登记探索关联，来源与原件不变', () async {
      final work = identity(source);
      final original = await seedDownload(work);
      var headerReads = 0;
      final provider = await resolveWorkCover(
          identity: work,
          candidates: ['$source${work.workId}'],
          fallbackCover: 'https://example.invalid/fallback.png',
          requestCategory: category(source),
          headersBuilder: (_) {
            headerReads++;
            throw StateError('本地命中不应走在线兜底');
          });
      await expectOriginal(provider, original);
      expect(headerReads, 0);
      final references = await exploreReferences(work);
      expect(references, hasLength(1));
      expect(references.single.kind, category(source));
      expect(claimStates(work, category(source)), [1]);
      final facts = (await store.inspect(work))!;
      expect(facts.sources, hasLength(1));
      expect(facts.sources.single.kind, CoverSourceKind.downloadOriginal);
      expect(p.equals(facts.sources.single.locator, original.path), isTrue);
      await expectNoGeneratedCopies(work);
    });
  }

  test('已知作品的非网络fallback原件也登记探索关联，不伪造本地下载来源', () async {
    final work = identity('jm');
    final original =
        await File(p.join(caseRoot.path, 'old-cover.png')).writeAsBytes(bytes);
    final provider = await resolveWorkCover(
        identity: work,
        candidates: const [],
        fallbackCover: original.path,
        requestCategory: CoverOwnerKind.comicExplore);
    await expectOriginal(provider, original);
    expect((await exploreReferences(work)).single.kind,
        CoverOwnerKind.comicExplore);
    expect(claimStates(work, CoverOwnerKind.comicExplore), [1]);
    expect((await store.inspect(work))!.sources, isEmpty);
    await expectNoGeneratedCopies(work);
  });

  for (final catalog in [true, false]) {
    test('${catalog ? 'catalog原件探测' : 'fallback路径查找'}等待中清理后，旧请求不创建探索关联',
        () async {
      final work = identity(catalog ? 'pixiv' : 'jm');
      final kind = category(work.sourceKey);
      final original = catalog
          ? await seedDownload(work)
          : await File(p.join(caseRoot.path, 'pending-cover.png'))
              .writeAsBytes(bytes);
      final gate = _FileGate(
          original.path, catalog ? _PauseAt.sourceProbe : _PauseAt.existence);
      IOOverrides.global = gate;
      final pending = resolveWorkCover(
          identity: work,
          candidates: catalog ? ['${work.sourceKey}${work.workId}'] : const [],
          fallbackCover:
              catalog ? 'https://example.invalid/unused.png' : original.path,
          requestCategory: kind);
      try {
        await gate.entered.future.timeout(const Duration(seconds: 10));
        await store.clearCategory(kind);
        gate.release();
        await expectOriginal(await pending, original);
        expect(await exploreReferences(work), isEmpty);
        expect(claimStates(work, kind), isEmpty);
      } finally {
        gate.release();
        try {
          await pending;
        } finally {
          IOOverrides.global = savedOverrides;
        }
      }

      // 新的明确探索请求捕获清理后的代际，可以重新登记及激活。
      final provider = await resolveWorkCover(
          identity: work,
          candidates: catalog ? ['${work.sourceKey}${work.workId}'] : const [],
          fallbackCover: original.path,
          requestCategory: kind);
      await expectOriginal(provider, original);
      expect((await exploreReferences(work)).single.kind, kind);
      expect(claimStates(work, kind), [1]);
      await store.clearCategory(kind);
      expect(claimStates(work, kind), [0]);
      await resolveWorkCover(
          identity: work,
          candidates: catalog ? ['${work.sourceKey}${work.workId}'] : const [],
          fallbackCover: original.path);
      expect(claimStates(work, kind), [0], reason: '普通详情请求不能复活已清探索申请');
      await resolveWorkCover(
          identity: work,
          candidates: catalog ? ['${work.sourceKey}${work.workId}'] : const [],
          fallbackCover: original.path,
          requestCategory: kind);
      expect(claimStates(work, kind), [1]);
      await expectNoGeneratedCopies(work);
    });
  }

  test('普通分类和未知身份即使命中真实catalog原件，也不能推测探索归属', () async {
    final work = identity('jm');
    final original = await seedDownload(work);
    final local = LocalLibraryManager()
        .findCachedById('${work.sourceKey}${work.workId}')!;
    final ordinary = await resolveWorkCover(
        identity: work, candidates: ['jm${work.workId}']);
    await expectOriginal(ordinary, original);
    expect(await exploreReferences(work), isEmpty);
    final unknown = await resolveWorkCover(
        exactLocalId: local.id,
        candidates: ['jm${work.workId}'],
        requestCategory: CoverOwnerKind.comicExplore);
    await expectOriginal(unknown, original);
    expect(await exploreReferences(work), isEmpty,
        reason: '找到本地候选不等于调用方已提供可靠的探索作品身份');
    expect(claimStates(work, CoverOwnerKind.comicExplore), isEmpty);
    await expectNoGeneratedCopies(work);
  });

  test('本地fallback不存在或读取失败时不登记探索关联', () async {
    for (final unreadable in [false, true]) {
      final work = identity('jm', unreadable ? 1 : 0);
      final original = File(
          p.join(caseRoot.path, unreadable ? 'unreadable.png' : 'missing.png'));
      _FileGate? gate;
      if (unreadable) {
        await original.writeAsBytes(bytes);
        gate = _FileGate(original.path, _PauseAt.existence, failExistence: true)
          ..release();
        IOOverrides.global = gate;
      }
      try {
        final provider = await resolveWorkCover(
            identity: work,
            candidates: const [],
            fallbackCover: original.path,
            requestCategory: CoverOwnerKind.comicExplore);
        expect(provider, isNull);
        if (gate != null) expect(gate.entered.isCompleted, isTrue);
        expect(await exploreReferences(work), isEmpty);
        expect(claimStates(work, CoverOwnerKind.comicExplore), isEmpty);
        expect(await store.entitiesForWork(work), isEmpty);
      } finally {
        gate?.release();
        IOOverrides.global = savedOverrides;
      }
    }
  });
}
