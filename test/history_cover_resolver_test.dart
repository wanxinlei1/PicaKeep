import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:async';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/history_cover_resolver.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/foundation/work_cover_provider.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/image_disk_quota_fixture.dart';
import 'support/http_image_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

History _history(String target, String cover,
        {HistoryType type = const HistoryType(2)}) =>
    History(type, DateTime(2026), target, '', cover, 1, 1, target);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  final savedQuota = ImageDiskQuota.overrideForTesting;
  final savedMode = managedDataSourceMode;
  final savedSources = List<ComicSource>.of(ComicSource.sources);
  late Directory workspace;
  late File originalCover;
  final covers = <String, File>{};
  const metadataUrl = 'https://example.com/metadata-cover.jpg';

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('history_cover_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    setManagedDataRootOverride(workspace.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[22] = p.join(workspace.path, 'downloads');
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    final directory = await Directory(p.join(appdata.settings[22], 'Fixture'))
        .create(recursive: true);
    originalCover = await File(p.join(directory.path, 'cover.png'))
        .writeAsBytes(base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='));
    final db = sqlite3.open(p.join(appdata.settings[22], 'download.db'));
    try {
      db.execute('CREATE TABLE download(id TEXT PRIMARY KEY,title TEXT,'
          'subtitle TEXT,time INT,directory TEXT,size REAL,json TEXT)');
      db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
        'jm123',
        'Fixture',
        'Author',
        1710000000000,
        'Fixture',
        1.0,
        jsonEncode({
          'comicId': '123',
          'name': 'Fixture',
          'author': 'Author',
          'cover': metadataUrl,
          'downloadedChapters': [0],
          'epNames': ['First'],
        }),
      ]);
      Future<void> addRecord(String id, String source, String workId) async {
        final directory = await Directory(p.join(appdata.settings[22], id))
            .create(recursive: true);
        covers[id] = await File(p.join(directory.path, 'cover.png'))
            .writeAsBytes(await originalCover.readAsBytes());
        db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
          id,
          id,
          'Author',
          1710000000001,
          id,
          1.0,
          jsonEncode({
            'id': id,
            'name': id,
            'sourceKey': source,
            'comicId': workId,
            'cover': metadataUrl,
            'downloadedEps': [0],
          }),
        ]);
      }

      // 裸 ID 同时是另一源的真实记录；不能靠“先命中”决定历史封面。
      await addRecord('123', 'nhentai', '123');
      await addRecord('456', 'pixiv', '456');
      await addRecord('321', 'Komiic', '321');
      await addRecord('pixiv321', 'pixiv', '321');
      await addRecord('789', 'pixiv', '789');
      await addRecord('komiic789', 'Komiic', '789');
    } finally {
      db.dispose();
    }
    await LocalLibraryManager().refresh();
  });

  tearDownAll(() async {
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    downloadManager.dispose();
    LocalTrashStore.instance.dispose();
    ImageDiskQuota.overrideForTesting = savedQuota;
    PathProviderPlatform.instance = savedPaths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    await workspace.delete(recursive: true);
  });

  test('有效但过时的历史绝对路径不能压过当前下载封面', () async {
    final obsolete = await File(p.join(workspace.path, 'obsolete.png'))
        .writeAsBytes(await originalCover.readAsBytes());
    final provider = await resolveHistoryCover(_history('123', obsolete.path));
    expect(provider, isA<FileImage>());
    expect((provider as FileImage).file.path, originalCover.path);
    final facts = await (await CoverLifecycleStore.forCurrentRoot())
        .inspect(CoverIdentity.fromSource('jm', '123')!);
    expect(facts!.sources.single.locator, originalCover.path);
    expect(facts.sources.single.kind, CoverSourceKind.downloadOriginal);
    expect(facts.retention, CoverRetention.local);
  });

  test('本地已下载时优先原文件，即使历史仍保存在线地址', () async {
    final provider = await resolveHistoryCover(_history('123', metadataUrl));
    expect(provider, isA<FileImage>());
    expect((provider as FileImage).file.path, originalCover.path);
  });

  test('跳过另一来源裸 ID，继续找到正确 JM 下载', () async {
    expect(LocalLibraryManager().findCachedById('123')?.originalId, '123');
    final provider = await resolveHistoryCover(_history('123', metadataUrl));
    expect((provider as FileImage).file.path, originalCover.path);
    expect(provider.file.path, isNot(covers['123']!.path));
  });

  test('只有另一来源同号下载时保留在线兜底，不采用错图和错元数据', () async {
    final provider = await resolveHistoryCover(_history('456', metadataUrl));
    expect(provider, isA<StreamImageProvider>());
    final missing = await resolveHistoryCover(
        _history('456', p.join(workspace.path, 'missing.png')));
    expect(missing, isNull);
  });

  test('Pixiv 裸历史 ID 与下载前缀匹配，并核对来源', () async {
    for (final target in ['321', 'pixiv321']) {
      final provider = await resolveHistoryCover(
          _history(target, metadataUrl, type: HistoryType.pixiv));
      expect((provider as FileImage).file.path, covers['pixiv321']!.path);
    }
  });

  test('Komiic 历史大小写与下载前缀映射一致，并跳过裸 ID', () async {
    for (final target in ['789', 'komiic789']) {
      final provider = await resolveHistoryCover(
          _history(target, metadataUrl, type: HistoryType('Komiic'.hashCode)));
      expect((provider as FileImage).file.path, covers['komiic789']!.path);
    }
  });

  test('未知历史只采用精确本地 ID，不从裸数字推断来源', () async {
    final wrong = await resolveHistoryCover(
        _history('123', metadataUrl, type: HistoryType.other));
    expect(wrong, isA<StreamImageProvider>());
    final local = LocalLibraryManager().findCachedById('jm123')!;
    final exact = await resolveHistoryCover(
        _history(local.id, metadataUrl, type: HistoryType.other));
    expect((exact as FileImage).file.path, originalCover.path);
  });

  test('无鉴权头的在线封面也经过磁盘缓存，不额外缓存原始字节', () async {
    final provider = await resolveHistoryCover(
        _history('missing', metadataUrl, type: HistoryType.other));
    expect(provider, isA<StreamImageProvider>());
    expect((provider as StreamImageProvider).cacheRawBytes, isFalse);
    expect(provider.loadWithProgress, isNotNull);
  });

  test('不同账号请求头不能复用同一内存身份，身份不暴露凭据', () async {
    var cookie = 'first-secret';
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
        key: 'pixiv',
        name: 'fixture',
        imageHeadersBuilder: (_) => {'Cookie': cookie},
      ));
    final item = _history('missing', metadataUrl, type: HistoryType.pixiv);
    final first = await resolveHistoryCover(item) as StreamImageProvider;
    cookie = 'second-secret';
    final second = await resolveHistoryCover(item) as StreamImageProvider;
    expect(first.key, isNot(second.key));
    expect(first.key, isNot(contains('first-secret')));
    expect(second.key, isNot(contains('second-secret')));
  });

  test('没有作品和在线地址的失效旧路径返回空，不复活旧绝对路径', () async {
    final provider = await resolveHistoryCover(
        _history('missing', p.join(workspace.path, 'deleted.png')));
    expect(provider, isNull);
  });

  test('本地封面缺失时从下载元数据恢复在线地址', () async {
    await originalCover.delete();
    final provider = await resolveHistoryCover(
        _history('123', p.join(workspace.path, 'deleted.png')));
    expect(provider, isA<StreamImageProvider>());
    expect((provider as StreamImageProvider).key, contains(metadataUrl));
  });

  test('本地可读但不可解码时自动回退网络，原件保持原样', () async {
    final saved = workCoverImageManagerForTesting;
    final fixture = await HttpImageFixture.start((_, __) => HttpImageReply(syntheticHttpPng()));
    final dio = directImageDio();
    workCoverImageManagerForTesting = OnlineImageManager.forTesting(dio);
    try {
      await originalCover.writeAsBytes([1, 2, 3]);
      App.notifyLocalDataChanged();
      final provider = WorkCoverProvider(key: 'bad-local-real-codec',
          identity: CoverIdentity.fromSource('jm', '123'), candidates: const ['jm123'],
          url: fixture.url('/recovered.png'));
      final completer = Completer<ImageInfo>();
      final stream = provider.resolve(ImageConfiguration.empty);
      final listener = ImageStreamListener((image, _) => completer.complete(image),
          onError: (Object error, StackTrace? stack) => completer.completeError(error, stack));
      stream.addListener(listener);
      final image = await completer.future.timeout(const Duration(seconds: 10));
      stream.removeListener(listener);
      expect(image.image.width, greaterThan(0));
      image.dispose();
      expect(fixture.requests, hasLength(1));
      expect(await originalCover.readAsBytes(), [1, 2, 3]);
    } finally {
      workCoverImageManagerForTesting = saved;
      dio.close(force: true);
      await fixture.close();
      await originalCover.delete();
    }
  });

  test('本地 UUID 删除后的旧封面路径被新作品复用时，不显示新作品封面', () async {
    final savedPaths = appdata.settings[localComicPathsSettingIndex];
    final parent = await Directory(p.join(workspace.path, 'uuid-albums')).create();
    final original = await Directory(p.join(parent.path, 'reused')).create();
    final cover = File(p.join(original.path, 'cover.png'));
    final bytes = await covers.values.first.readAsBytes();
    await cover.writeAsBytes(bytes);
    final legacyTarget = 'local_album::${original.path}';
    final identity = localCoverIdentityForPath(original.path,
        aliases: [legacyTarget]);
    appdata.settings[localComicPathsSettingIndex] =
        encodeLocalComicPathList([parent.path]);
    try {
      await original.delete(recursive: true);
      forgetLocalCoverLocation(original.path);
      await original.create();
      await cover.writeAsBytes(bytes);
      final replacement = localCoverIdentityForPath(original.path,
          aliases: [legacyTarget]);
      expect(replacement, isNot(identity));
      await LocalLibraryManager().refresh();
      expect(LocalLibraryManager()
          .findCachedById(localCoverReference(replacement)), isNotNull);
      for (final target in [localCoverReference(identity), legacyTarget]) {
        final provider = await resolveHistoryCover(
            _history(target, cover.path, type: HistoryType.localAlbum));
        expect(provider, isNull,
            reason: '旧引用 $target 不能绕过 UUID 当前位置去读复用后的绝对路径');
      }
      expect(await cover.readAsBytes(), bytes);
    } finally {
      appdata.settings[localComicPathsSettingIndex] = savedPaths;
      await LocalLibraryManager().refresh();
    }
  });
}
