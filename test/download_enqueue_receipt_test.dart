import 'dart:ffi';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/download_enqueue_receipt.dart';
import 'package:picakeep/foundation/pixiv_download_root.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:sqlite3/open.dart';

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
  test(
      'gallery receipts atomically deduplicate, persist and reject failed save without losing accepted task',
      () async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    final root = await Directory.systemTemp.createTemp('pk062_receipt_');
    final oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    await App.init(dataPathOverride: p.join(root.path, 'data'));
    final manager = OnlineDownloadManager.instance;
    manager.pauseAll();
    NhentaiComic comic(String id) => NhentaiComic(
        id,
        'Neutral',
        '',
        '',
        {
          'Pages': ['3']
        },
        false,
        ['', '', ''],
        [],
        '');
    PixivComicInfo pixivComic(String id) => PixivComicInfo(
          id: id,
          title: '作品$id',
          author: '作者',
          authorId: '1',
          coverUrl: '',
          tags: const [],
          description: '',
          pageCount: 1,
          illustType: pixivIllustTypeIllust,
          likeCount: 0,
          viewCount: 0,
          width: 100,
          height: 100,
          isOriginal: false,
          createDate: '2026-01-01',
          uploadDate: '2026-01-01',
          userId: '1',
        );
    try {
      final concurrent = await Future.wait([
        manager.enqueueNhentai(comic('6201')),
        manager.enqueueNhentai(comic('6201'))
      ]);
      expect(
          concurrent.map((r) => (r.subData as DownloadEnqueueReceipt).status),
          [DownloadEnqueueStatus.added, DownloadEnqueueStatus.existing]);
      expect(
          (await manager.existingBatchSingleWorkReceipt(
                  sourceKey: 'nhentai', candidateIds: const ['nhentai6201']))
              ?.status,
          DownloadEnqueueStatus.existing);
      expect(
          ((await manager.enqueueNhentaiForBatch(comic('6201'))).subData
                  as DownloadEnqueueReceipt)
              .status,
          DownloadEnqueueStatus.existing);
      final eh = await manager.enqueueEhentai(Gallery(
          'Neutral',
          'manga',
          '',
          '',
          0,
          null,
          '',
          {},
          [],
          {},
          false,
          'https://e-hentai.org/g/6202/fixture/',
          '3',
          20,
          [],
          'jpg',
          100,
          null));
      expect((eh.subData as DownloadEnqueueReceipt).status,
          DownloadEnqueueStatus.added);
      expect(manager.tasks.length, 2);
      await manager.loadQueue();
      expect(manager.tasks.length, 2);
      expect(manager.tasks.every((t) => t.paused), isTrue);

      final downloadManager = DownloadManager();
      await downloadManager.init();
      downloadManager.upsertDbRecordOnly(
        NhentaiDownloadedComic(comicID: '6204', title: '已下载作品'),
        'existing-6204',
      );
      expect(
          (await manager.existingBatchSingleWorkReceipt(
                  sourceKey: 'nhentai', candidateIds: const ['nhentai6204']))
              ?.status,
          DownloadEnqueueStatus.existing);
      expect(
          ((await manager.enqueueNhentaiForBatch(comic('6204'))).subData
                  as DownloadEnqueueReceipt)
              .status,
          DownloadEnqueueStatus.existing);
      expect(
          manager.tasks.any((task) => task.taskId == 'nhentai6204'), isFalse);

      final pixivLibrary = PixivLibrary(effectivePixivDownloadRoot());
      await pixivLibrary.initialize();
      final pixivFolder = pixivLibrary.defaultFolder;
      const pixivId = '6205';
      const pixivFileName = 'existing-6205.png';
      await File(p.join(pixivFolder.path, pixivFileName)).writeAsBytes([1]);
      final pixivDb = PixivLibrary.openDownloads(pixivFolder.path);
      try {
        pixivDb
            .execute('INSERT OR REPLACE INTO download VALUES(?,?,?,?,?,?,?)', [
          'pixiv$pixivId',
          '已有 Pixiv 作品',
          '作者',
          DateTime.utc(2026).millisecondsSinceEpoch,
          pixivFileName,
          1.0,
          jsonEncode({'sourceKey': 'pixiv', 'id': 'pixiv$pixivId'}),
        ]);
      } finally {
        pixivDb.dispose();
      }
      expect(
          (await manager.existingBatchSingleWorkReceipt(
                  sourceKey: 'pixiv', candidateIds: const ['pixiv$pixivId']))
              ?.status,
          DownloadEnqueueStatus.existing);
      expect(
          ((await manager.enqueuePixivForBatch(pixivComic(pixivId))).subData
                  as DownloadEnqueueReceipt)
              .status,
          DownloadEnqueueStatus.existing);
      expect(
          manager.tasks.any((task) => task.taskId == 'pixiv$pixivId'), isFalse);

      final queue = File(p.join(root.path, 'download', 'download_queue.json'));
      await queue.delete();
      await Directory(queue.path).create();
      final failed = await manager.enqueueNhentai(comic('6203'));
      expect(failed.error, isTrue);
      expect(manager.tasks.length, 2);
      expect(manager.tasks.any((t) => t.taskId == 'nhentai6203'), isFalse);
    } finally {
      DownloadManager().dispose();
      PathProviderPlatform.instance = oldPaths;
      await root.delete(recursive: true);
    }
  });
}
