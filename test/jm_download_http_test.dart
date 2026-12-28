import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/download_stream_file.dart';
import 'package:picakeep/foundation/image_loader/jm_image_recombine.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/http_image_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

JmComicInfo _jm({String episode = '501'}) => JmComicInfo(
    id: '41',
    title: 'HTTP Fixture',
    authors: [],
    description: '',
    likes: 0,
    views: 0,
    comments: 0,
    tags: [],
    works: [],
    actors: [],
    series: {1: episode},
    epNames: ['One'],
    isFavourite: false,
    isLiked: false,
    coverUrl: '',
    relatedComics: []);

// A small PNG body with untrusted large IHDR dimensions. The real Flutter
// descriptor can inspect this header; JM admission must refuse before codec
// pixel decoding could allocate the declared raster or notice the short IDAT.
Uint8List _overBudgetHeader(Uint8List original) {
  final bytes = Uint8List.fromList(original);
  final data = ByteData.sublistView(bytes);
  data.setUint32(16, 4096, Endian.big);
  data.setUint32(20, 4096, Endian.big);
  var crc = 0xffffffff;
  for (final value in bytes.sublist(12, 29)) {
    crc ^= value;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0);
    }
  }
  data.setUint32(29, crc ^ 0xffffffff, Endian.big);
  return bytes;
}

// The dimensions from the reported page, with independently known row colors.
// Opaque RGB avoids attributing JPEG alpha conversion to restoration geometry.
Uint8List _reportedSizePng() {
  final image = img.Image(width: 2083, height: 3052, numChannels: 3);
  for (var y = 0; y < image.height; y++) {
    for (var x = 0; x < image.width; x++) {
      final blue = x < 694
          ? 32
          : x < 1388
              ? 128
              : 224;
      image.setPixelRgb(x, y, y & 255, y >> 8, blue);
    }
  }
  return img.encodePng(image);
}

Uint8List _smallPng() {
  final image = img.Image(width: 32, height: 41, numChannels: 4);
  for (var y = 0; y < image.height; y++) {
    for (var x = 0; x < image.width; x++) {
      image.setPixelRgba(x, y, x * 7, y * 6, (x + y) * 3, 255);
    }
  }
  return img.encodePng(image);
}

Uint8List _animatedGif() {
  final animation = img.Image(width: 8, height: 20, numChannels: 3)
    ..loopCount = 3;
  for (var frame = 0; frame < 3; frame++) {
    final current = frame == 0
        ? animation
        : animation.addFrame(img.Image(width: 8, height: 20, numChannels: 3));
    current.frameDuration = const [70, 130, 210][frame];
    for (var y = 0; y < current.height; y++) {
      for (var x = 0; x < current.width; x++) {
        current.setPixelRgb(x, y, frame * 80, y * 10, x * 30);
      }
    }
  }
  return img.encodeGif(animation);
}

void _expectReportedSizeRestoration(
    Uint8List bytes, JmDownloadImageEncoding encoding) {
  final decoded = encoding == JmDownloadImageEncoding.legacyJpeg
      ? img.decodeJpg(bytes)
      : img.decodePng(bytes);
  expect(decoded, isNotNull,
      reason: 'The extension must represent a complete real encoded image');
  expect([decoded!.width, decoded.height], [2083, 3052]);
  // Ten source blocks are 305 rows, except the final block containing 307.
  // This reference uses the reported dimensions, not the production mapper.
  final sourceRows = [
    for (var y = 2745; y < 3052; y++) y,
    for (var block = 8; block >= 0; block--)
      for (var y = block * 305; y < (block + 1) * 305; y++) y,
  ];
  final tolerance = encoding == JmDownloadImageEncoding.legacyJpeg ? 3 : 0;
  for (var y = 0; y < 3052; y++) {
    final sourceY = sourceRows[y];
    for (final (x, blue) in const [(0, 32), (1041, 128), (2082, 224)]) {
      final pixel = decoded.getPixel(x, y);
      final expected = [sourceY & 255, sourceY >> 8, blue];
      final actual = [pixel.r, pixel.g, pixel.b];
      for (var channel = 0; channel < 3; channel++) {
        if ((actual[channel] - expected[channel]).abs() > tolerance) {
          throw StateError('Restored row/strip mismatch at ($x,$y), '
              'source row $sourceY: $actual, expected $expected '
              '(tolerance $tolerance)');
        }
      }
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
  }
  final png = syntheticHttpPng();
  final smallWire = gzip.encode(png);
  final largeWire = GZipCodec(level: 0).encode(png);
  late final reportedSizePng = _reportedSizePng();
  final originalPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  final savedRecording = LogManager.recordingEnabled;
  late Directory workspace;
  late Directory root;
  final managers = <OnlineDownloadManager>[];

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('jm_http_download_056_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    LogManager.recordingEnabled = false;
  });
  setUp(() async {
    root = await workspace.createTemp('case-');
    appdata.settings[22] = root.path;
    managers.clear();
  });
  tearDown(() async {
    for (final manager in managers) {
      manager.pauseAll();
      manager.removeAll(manager.tasks.map((e) => e.id).toList());
      await manager.persistQueue();
      manager.version.dispose();
    }
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    LogManager.recordingEnabled = savedRecording;
    // Ordinary downloads instantiate the EH slot gate even for non-EH URLs.
    // Its cookie DB belongs to this suite's isolated App.dataPath.
    EhNetwork().cookieJar.dispose();
    await workspace.delete(recursive: true);
  });

  Future<HttpImageFixture> serve(
      HttpImageReply Function(Uri, String) handler) async {
    final fixture = await HttpImageFixture.start(handler);
    addTearDown(fixture.close);
    return fixture;
  }

  Dio dio() {
    final value = directImageDio();
    addTearDown(() => value.close(force: true));
    return value;
  }

  Future<void> waitTask(OnlineDownloadManager manager, OnlineDownloadTask task,
      {Duration timeout = const Duration(seconds: 20)}) async {
    if (task.completed || task.error != null) return;
    final done = Completer<void>();
    void changed() {
      if ((task.completed || task.error != null) && !done.isCompleted) {
        done.complete();
      }
    }

    manager.version.addListener(changed);
    try {
      await done.future.timeout(timeout);
    } finally {
      manager.version.removeListener(changed);
    }
  }

  Map<String, dynamic> record(String id) {
    final db = sqlite3.open(p.join(root.path, 'download.db'));
    try {
      return Map<String, dynamic>.from(jsonDecode(
          db.select('select json from download where id=?', [id]).single['json']
              as String));
    } finally {
      db.dispose();
    }
  }

  for (final mode in JmDownloadImageEncoding.values) {
    test('JM ${mode.value} 下载伪装后缀的多帧 GIF 原件并保留 gif 扩展名', () async {
      final raw = _animatedGif();
      final animation = img.decodeGif(raw)!;
      expect(animation.numFrames, 3);
      expect(
          animation.frames.map((frame) => frame.frameDuration), [70, 130, 210]);
      expect(animation.loopCount, 3);
      final originalHash = sha256.convert(raw);
      final previousHook = JmRecombine.stageHookForTesting;
      final stages = <JmRecombineStage>[];
      JmRecombine.stageHookForTesting = (stage, _) async => stages.add(stage);
      addTearDown(() => JmRecombine.stageHookForTesting = previousHook);
      final savedEncoding =
          appdata.settings[jmDownloadImageEncodingSettingIndex];
      addTearDown(() => appdata.settings[jmDownloadImageEncodingSettingIndex] =
          savedEncoding);
      appdata.settings[jmDownloadImageEncodingSettingIndex] = mode.value;
      var failGap = true;
      final fixture = await serve((uri, __) => failGap && uri.path == '/gap.jpg'
          ? HttpImageReply([])
          : HttpImageReply(gzip.encode(raw), encoding: 'gzip'));
      final urls = [
        fixture.url('/animation.jpg?format=webp&version=1'),
        fixture.url('/animation.webp?download=animation.jpg'),
        fixture.url('/gap.jpg?format=gif'),
      ];
      final manager = OnlineDownloadManager.forTesting(
          downloadRoot: root.path,
          imageDio: dio(),
          chapterLoader: (_, __, ___, ____) async => Res(urls));
      managers.add(manager);
      expect((await manager.enqueueJm(_jm(episode: '220981'))).success, isTrue);
      final task = manager.tasks.single;
      await waitTask(manager, task);
      expect(task.error, isNotNull);
      expect(task.completed, isFalse);
      final chapter = Directory(p.join(root.path, 'HTTP Fixture', '1'));
      for (var page = 1; page <= 2; page++) {
        final bytes =
            await File(p.join(chapter.path, '$page.gif')).readAsBytes();
        expect(bytes, orderedEquals(raw), reason: 'GIF 不得受 JPEG/PNG 保存设置影响');
        expect(sha256.convert(bytes), originalHash,
            reason: '原件哈希一致保证帧内容、帧时长和循环次数完整保留');
      }
      expect(
          (await chapter.list().toList())
              .map((entry) => p.basename(entry.path)),
          unorderedEquals(['1.gif', '2.gif']));
      expect(
          fixture.requests
              .where((uri) => uri.path != '/gap.jpg')
              .map((uri) => uri.toString()),
          unorderedEquals([
            '/animation.jpg?format=webp&version=1',
            '/animation.webp?download=animation.jpg',
          ]),
          reason: '两个伪装后缀均须按实际 GIF 格式处理');
      expect(
          fixture.requests.where((uri) => uri.path == '/gap.jpg'), isNotEmpty,
          reason: '失败页允许下载器按既有策略重试，不限制并发请求顺序');
      expect(stages, isEmpty, reason: 'GIF 直通不得进入解码、重排或编码执行槽');
      fixture.requests.clear();
      failGap = false;
      manager.retry(task.id);
      await waitTask(manager, task);
      expect(task.error, isNull);
      expect(task.completed, isTrue);
      expect(fixture.requests.map((uri) => uri.toString()),
          ['/gap.jpg?format=gif'],
          reason: '重试只补缺页，已落盘的 .gif 必须作为有效下载检查点');
      for (var page = 1; page <= urls.length; page++) {
        expect(
            sha256.convert(
                await File(p.join(chapter.path, '$page.gif')).readAsBytes()),
            originalHash);
      }
      expect(stages, isEmpty);
      expect(record('jm41')['chapterPageCounts'], {'0': 3});
    });
  }

  for (final missing in [2, 3]) {
    test(
        'JM production HTTP missing page $missing retries only gap, then DB/queue complete',
        () async {
      var fail = true;
      final fixture = await serve((uri, headers) {
        expect(headers.toLowerCase(), contains('accept-encoding: gzip\r\n'));
        if (fail && uri.path == '/$missing.png') return HttpImageReply([]);
        return HttpImageReply(missing == 2 ? smallWire : largeWire,
            encoding: 'gzip');
      });
      final manager = OnlineDownloadManager.forTesting(
          downloadRoot: root.path,
          imageDio: dio(),
          chapterLoader: (_, __, ___, ____) async =>
              Res([for (var i = 1; i <= 3; i++) fixture.url('/$i.png')]));
      managers.add(manager);
      expect((await manager.enqueueJm(_jm())).success, isTrue);
      final task = manager.tasks.single;
      await waitTask(manager, task);
      expect(task.completed, isFalse);
      expect(task.error, isNotNull);
      expect(task.completedChapters, isEmpty);
      final chapter = p.join(root.path, 'HTTP Fixture', '1');
      expect(await File(p.join(chapter, '$missing.png')).exists(), isFalse);
      final preserved = <int, Digest>{};
      for (var i = 1; i <= 3; i++) {
        if (i == missing) continue;
        final file = File(p.join(chapter, '$i.png'));
        expect(await file.readAsBytes(), png);
        preserved[i] = sha256.convert(await file.readAsBytes());
      }
      await manager.persistQueue();
      expect(
          jsonDecode(await File(p.join(root.path, 'download_queue.json'))
              .readAsString()),
          isNotEmpty);
      fixture.requests.clear();
      fail = false;
      var sawCompleted = false;
      void verifyCommitOrder() {
        if (!task.completed) return;
        sawCompleted = true;
        expect(record('jm41')['downloadedChapters'], [0]);
        expect(
            jsonDecode(File(p.join(root.path, 'download_queue.json'))
                .readAsStringSync()),
            isEmpty);
        expect(File(p.join(chapter, '$missing.png')).readAsBytesSync(), png);
      }

      manager.version.addListener(verifyCommitOrder);
      try {
        manager.retry(task.id);
        await waitTask(manager, task);
      } finally {
        manager.version.removeListener(verifyCommitOrder);
      }
      expect(task.error, isNull);
      expect(task.completed, isTrue);
      expect(sawCompleted, isTrue);
      expect(fixture.requests.map((u) => u.path), ['/$missing.png']);
      for (final entry in preserved.entries) {
        expect(
            sha256.convert(
                await File(p.join(chapter, '${entry.key}.png')).readAsBytes()),
            entry.value);
      }
      expect(record('jm41')['chapterPageCounts'], {'0': 3});
      expect(
          await Directory(chapter)
              .list()
              .where((f) => f.path.endsWith('.part'))
              .toList(),
          isEmpty);
    });
  }

  test(
      'JM real budget refusal preserves completed checkpoint and retry never publishes scrambled bytes',
      () async {
    final largeHeader = _overBudgetHeader(png);
    final buffer = await ui.ImmutableBuffer.fromUint8List(largeHeader);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      expect([descriptor.width, descriptor.height], [4096, 4096]);
    } finally {
      descriptor.dispose();
      buffer.dispose();
    }
    final fixture = await serve((uri, _) =>
        HttpImageReply(uri.path == '/second.png' ? largeHeader : png));
    final manager = OnlineDownloadManager.forTesting(
        downloadRoot: root.path,
        imageDio: dio(),
        chapterLoader: (_, __, index, ___) async =>
            Res([fixture.url(index == 0 ? '/first.png' : '/second.png')]));
    managers.add(manager);
    const comic = JmComicInfo(
        id: '41',
        title: 'Budget checkpoint fixture',
        authors: [],
        description: '',
        likes: 0,
        views: 0,
        comments: 0,
        tags: [],
        works: [],
        actors: [],
        series: {1: '501', 2: '220981'},
        epNames: ['Preserved', 'Budget refusal'],
        isFavourite: false,
        isLiked: false,
        coverUrl: '',
        relatedComics: []);
    expect((await manager.enqueueJm(comic)).success, isTrue);
    final task = manager.tasks.single;
    await waitTask(manager, task);
    expect(task.completed, isFalse);
    expect(task.completedChapters, {0});
    expect(task.error, contains('JM 图片重组超出安全内存预算'));
    expect(task.error, contains('"width":4096'));
    expect(task.error, contains('"height":4096'));
    expect(task.error, contains('"maximumWorkingBytes":134217728'));
    final book = Directory(p.join(root.path, comic.title));
    final complete = File(p.join(book.path, '1', '1.png'));
    expect(await complete.readAsBytes(), png);
    final preserved = sha256.convert(await complete.readAsBytes());
    final rejected = Directory(p.join(book.path, '2'));
    expect(await rejected.list().where((entity) => entity is File).toList(),
        isEmpty,
        reason: 'No original scrambled image or partial file may be published');
    await manager.persistQueue();
    final queue = jsonDecode(
            await File(p.join(root.path, 'download_queue.json')).readAsString())
        as List;
    expect(queue.single['completedChapters'], [0]);
    expect(record('jm41')['downloadedChapters'], [0]);
    fixture.requests.clear();
    manager.retry(task.id);
    await waitTask(manager, task);
    expect(task.completed, isFalse);
    expect(task.completedChapters, {0});
    expect(task.error, contains('重组超出安全内存预算'));
    expect(
        fixture.requests.map((uri) => uri.path), isNot(contains('/first.png')));
    expect(fixture.requests, isNotEmpty);
    expect(fixture.requests.every((uri) => uri.path == '/second.png'), isTrue);
    expect(sha256.convert(await complete.readAsBytes()), preserved);
    expect(await rejected.list().where((entity) => entity is File).toList(),
        isEmpty);
  });

  for (final mode in JmDownloadImageEncoding.values) {
    test(
        'JM 2083x3052 ${mode.value} real HTTP resumes only missing page and preserves original files',
        () async {
      appdata.settings[jmDownloadImageEncodingSettingIndex] = mode.value;
      var failGap = true;
      final fixture = await serve((uri, _) => HttpImageReply(
          failGap && uri.path == '/gap.png' ? [] : reportedSizePng));
      Future<Res<List<String>>> loader(
              String _, String __, int chapter, String ____) async =>
          Res(chapter == 0
              ? [fixture.url('/original.png')]
              : [fixture.url('/restored.png'), fixture.url('/gap.png')]);
      final manager = OnlineDownloadManager.forTesting(
          downloadRoot: root.path, imageDio: dio(), chapterLoader: loader);
      managers.add(manager);
      const comic = JmComicInfo(
          id: '41',
          title: 'Reported size checkpoint',
          authors: [],
          description: '',
          likes: 0,
          views: 0,
          comments: 0,
          tags: [],
          works: [],
          actors: [],
          series: {1: '501', 2: '220981'},
          epNames: ['Original pass-through', 'Restored pages'],
          isFavourite: false,
          isLiked: false,
          coverUrl: '',
          relatedComics: []);
      expect((await manager.enqueueJm(comic)).success, isTrue);
      final task = manager.tasks.single;
      await waitTask(manager, task, timeout: const Duration(seconds: 60));
      expect(task.completed, isFalse);
      expect(task.error, isNotNull);
      expect(task.error, isNot(contains('安全内存预算')),
          reason: 'The reported dimensions must be restored without resizing');
      expect(task.completedChapters, {0});
      final book = p.join(root.path, comic.title);
      final original = File(p.join(book, '1', '1.png'));
      expect(await original.readAsBytes(), reportedSizePng,
          reason:
              'The no-reorder chapter preserves every original encoded byte');
      final originalHash = sha256.convert(await original.readAsBytes());
      final extension =
          mode == JmDownloadImageEncoding.legacyJpeg ? '.jpg' : '.png';
      final restored = File(p.join(book, '2', '1$extension'));
      final restoredBytes = await restored.readAsBytes();
      _expectReportedSizeRestoration(restoredBytes, mode);
      final restoredHash = sha256.convert(restoredBytes);
      final gap = File(p.join(book, '2', '2$extension'));
      expect(await gap.exists(), isFalse);
      final neighbor = File(p.join(book, '2', '99.jpeg'));
      const neighborBytes = [0xff, 0xd8, 0xff, 0x12, 0x34, 0xff, 0xd9];
      await neighbor.writeAsBytes(neighborBytes);
      await manager.persistQueue();
      final queued = jsonDecode(
          await File(p.join(root.path, 'download_queue.json'))
              .readAsString()) as List;
      expect(queued.single['completedChapters'], [0]);
      expect(queued.single['jmImageEncoding'], mode.value);
      expect(record('jm41')['downloadedChapters'], [0]);

      appdata.settings[jmDownloadImageEncodingSettingIndex] =
          (mode == JmDownloadImageEncoding.legacyJpeg
                  ? JmDownloadImageEncoding.losslessPng
                  : JmDownloadImageEncoding.legacyJpeg)
              .value;
      fixture.requests.clear();
      failGap = false;
      final restarted = OnlineDownloadManager.forTesting(
          downloadRoot: root.path, imageDio: dio(), chapterLoader: loader);
      managers.add(restarted);
      await restarted.loadQueue(strict: true);
      final resumed = restarted.tasks.single;
      expect(resumed.jmImageEncoding, mode);
      restarted.retry(resumed.id);
      await waitTask(restarted, resumed, timeout: const Duration(seconds: 60));
      // Completion is notified before the runner's queued persistence drains.
      await restarted.persistQueue();
      expect(resumed.error, isNull);
      expect(resumed.completed, isTrue);
      expect(resumed.completedChapters, {0, 1});
      expect(fixture.requests.map((uri) => uri.path), ['/gap.png']);
      _expectReportedSizeRestoration(await gap.readAsBytes(), mode);
      expect(sha256.convert(await original.readAsBytes()), originalHash);
      expect(sha256.convert(await restored.readAsBytes()), restoredHash);
      expect(await neighbor.readAsBytes(), neighborBytes);
      expect(record('jm41')['downloadedChapters'], [0, 1]);
      expect(record('jm41')['chapterPageCounts'], {'0': 1, '1': 2});
      expect(
          jsonDecode(await File(p.join(root.path, 'download_queue.json'))
              .readAsString()),
          isEmpty);
      expect(
          await Directory(book)
              .list(recursive: true)
              .where((entity) => entity.path.endsWith('.part'))
              .toList(),
          isEmpty);
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final mode in JmDownloadImageEncoding.values) {
    test(
        'JM ${mode.value} task snapshots persisted encoding and writes matching real bytes/extension',
        () async {
      appdata.settings[jmDownloadImageEncodingSettingIndex] = mode.value;
      final fixture = await serve((_, __) => HttpImageReply(png));
      Future<Res<List<String>>> loader(
              String _, String __, int ___, String ____) async =>
          Res([fixture.url('/page.png')]);
      final manager = OnlineDownloadManager.forTesting(
          downloadRoot: root.path, imageDio: dio(), chapterLoader: loader);
      managers.add(manager);
      manager.pauseAll();
      const comic = JmComicInfo(
          id: '41',
          title: 'Encoding fixture',
          authors: [],
          description: '',
          likes: 0,
          views: 0,
          comments: 0,
          tags: [],
          works: [],
          actors: [],
          series: {1: '220981'},
          epNames: ['One'],
          isFavourite: false,
          isLiked: false,
          coverUrl: '',
          relatedComics: []);
      expect((await manager.enqueueJm(comic)).success, isTrue);
      final task = manager.tasks.single;
      expect(task.jmImageEncoding, mode);
      await manager.persistQueue();
      final queued = jsonDecode(
          await File(p.join(root.path, 'download_queue.json'))
              .readAsString()) as List;
      expect(queued.single['jmImageEncoding'], mode.value);
      appdata.settings[jmDownloadImageEncodingSettingIndex] =
          (mode == JmDownloadImageEncoding.legacyJpeg
                  ? JmDownloadImageEncoding.losslessPng
                  : JmDownloadImageEncoding.legacyJpeg)
              .value;
      if (mode == JmDownloadImageEncoding.legacyJpeg) {
        final legacyQueue = jsonDecode(jsonEncode(queued)) as List;
        (legacyQueue.single as Map).remove('jmImageEncoding');
        await File(p.join(root.path, 'download_queue.json'))
            .writeAsString(jsonEncode(legacyQueue));
        final legacy = OnlineDownloadManager.forTesting(
            downloadRoot: root.path, imageDio: dio(), chapterLoader: loader);
        managers.add(legacy);
        await legacy.loadQueue(strict: true);
        expect(legacy.tasks.single.jmImageEncoding,
            JmDownloadImageEncoding.losslessPng,
            reason:
                'pre-choice persisted tasks must preserve their old PNG behavior');
        await File(p.join(root.path, 'download_queue.json'))
            .writeAsString(jsonEncode(queued));
      }
      final restarted = OnlineDownloadManager.forTesting(
          downloadRoot: root.path, imageDio: dio(), chapterLoader: loader);
      managers.add(restarted);
      await restarted.loadQueue(strict: true);
      final restoredTask = restarted.tasks.single;
      expect(restoredTask.jmImageEncoding, mode);
      restarted.resumeAll();
      await waitTask(restarted, restoredTask);
      expect(restoredTask.completed, isTrue);
      expect(restoredTask.error, isNull);
      final extension =
          mode == JmDownloadImageEncoding.legacyJpeg ? '.jpg' : '.png';
      final chapter = p.join(root.path, comic.title, '1');
      final file = File(p.join(chapter, '1$extension'));
      final bytes = await file.readAsBytes();
      expect(img.decodeImage(bytes), isNotNull);
      expect(
          mode == JmDownloadImageEncoding.legacyJpeg
              ? img.decodeJpg(bytes)
              : img.decodePng(bytes),
          isNotNull);
      expect(
          await File(p.join(
                  chapter,
                  mode == JmDownloadImageEncoding.legacyJpeg
                      ? '1.png'
                      : '1.jpg'))
              .exists(),
          isFalse);
      expect(record('jm41')['downloadedChapters'], [0]);
      final existingHash = sha256.convert(bytes);
      fixture.requests.clear();
      expect((await restarted.enqueueJm(comic)).success, isTrue);
      expect(fixture.requests, isEmpty);
      expect(sha256.convert(await file.readAsBytes()), existingHash,
          reason: 'changing the global policy cannot convert completed files');
    });
  }

  for (final entry
      in {'small-wire': smallWire, 'large-wire': largeWire}.entries) {
    test(
        'local JM missing-page repair ${entry.key} uses same production HTTP bytes',
        () async {
      final fixture =
          await serve((_, __) => HttpImageReply(entry.value, encoding: 'gzip'));
      final chapter = await Directory(p.join(root.path, 'book', '1'))
          .create(recursive: true);
      final target = File(p.join(chapter.path, '1.png'));
      final neighbor = File(p.join(chapter.path, '1.jpg'));
      await neighbor.writeAsBytes([8, 9, 10]);
      final data = OnlineLocalReadingData(
          title: 'Local',
          id: 'jm41',
          rootDirectoryPath: chapter.parent.path,
          chapters: const {'1': 'One'},
          isJm: true,
          jmComicId: '41',
          imageDio: dio(),
          jmChapterLoader: (_) async =>
              (chapterId: '501', urls: [fixture.url('/1.png')]));
      expect(
          await data
              .loadImageNetwork(1, 1, target.path)
              .expand((e) => e)
              .toList(),
          png);
      expect(await target.readAsBytes(), png);
      expect(await neighbor.readAsBytes(), [8, 9, 10]);
      expect(await File('${target.path}.part').exists(), isFalse);
      expect(
          await data
              .loadImageNetwork(1, 1, target.path)
              .expand((e) => e)
              .toList(),
          png);
      expect(fixture.requests, hasLength(1));
    });
  }

  test(
      'local JM genuine truncated gzip never replaces old file; next retry works',
      () async {
    var fail = true;
    final fixture = await serve((_, __) => fail
        ? HttpImageReply(smallWire.sublist(0, smallWire.length - 5),
            encoding: 'gzip', declaredLength: smallWire.length)
        : HttpImageReply(smallWire, encoding: 'gzip'));
    final chapter =
        await Directory(p.join(root.path, 'book', '1')).create(recursive: true);
    final target = File(p.join(chapter.path, '1.png'));
    await target.writeAsBytes([]);
    final neighbor = File(p.join(chapter.path, '1.jpg'));
    await neighbor.writeAsBytes([7, 8]);
    final data = OnlineLocalReadingData(
        title: 'Local',
        id: 'jm41',
        rootDirectoryPath: chapter.parent.path,
        chapters: const {'1': 'One'},
        isJm: true,
        jmComicId: '41',
        imageDio: dio(),
        jmChapterLoader: (_) async =>
            (chapterId: '501', urls: [fixture.url('/1.png')]));
    await expectLater(
        data.loadImageNetwork(1, 1, target.path).toList(), throwsA(anything));
    expect(await target.readAsBytes(), isEmpty);
    expect(await neighbor.readAsBytes(), [7, 8]);
    expect(await File('${target.path}.part').exists(), isFalse);
    fail = false;
    expect(
        await data
            .loadImageNetwork(1, 1, target.path)
            .expand((e) => e)
            .toList(),
        png);
    expect(await neighbor.readAsBytes(), [7, 8]);
    expect(fixture.requests, hasLength(4));
  });

  test('ordinary picacg production stream still writes decoded gzip exactly',
      () async {
    final fixture =
        await serve((_, __) => HttpImageReply(largeWire, encoding: 'gzip'));
    final manager = OnlineDownloadManager.forTesting(
        downloadRoot: root.path,
        imageDio: dio(),
        chapterLoader: (_, __, ___, ____) async =>
            Res([fixture.url('/1.png')]));
    managers.add(manager);
    final comic = PicacgComicItem.fromApi(
        json: {'_id': '0123456789abcdef01234567', 'title': 'Ordinary'},
        eps: const ['One'],
        recommendation: const []);
    expect((await manager.enqueuePicacg(comic)).success, isTrue);
    final task = manager.tasks.single;
    await waitTask(manager, task);
    expect(task.error, isNull);
    expect(task.completed, isTrue);
    expect(
        await File(p.join(root.path, 'Ordinary', '1', '1.png')).readAsBytes(),
        png);
  });

  test('JM file recombine writes the same bytes into explicit staging',
      () async {
    final source = _smallPng();
    final directory = await root.createTemp('staging-identical-');
    for (final mode in JmDownloadImageEncoding.values) {
      final staging = File(p.join(directory.path, '${mode.value}.part'));
      final memory = await JmRecombine.recombine(source,
          epsId: '220981',
          scrambleId: kJmScrambleId,
          pictureName: 'identical-${mode.value}',
          originalExtension: '.png',
          encoding: mode);
      final fileResult = await JmRecombine.recombineToFile(source,
          epsId: '220981',
          scrambleId: kJmScrambleId,
          pictureName: 'identical-${mode.value}',
          originalExtension: '.png',
          encoding: mode,
          stagingPath: staging.path);
      expect(fileResult.length, memory.bytes.length, reason: mode.value);
      expect(fileResult.extension, memory.extension, reason: mode.value);
      expect(await staging.readAsBytes(), memory.bytes, reason: mode.value);
    }
  });

  test('segments <= 1 file recombine copies original bytes and extension',
      () async {
    final source = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7]);
    final directory = await root.createTemp('staging-passthrough-');
    final staging = File(p.join(directory.path, 'page.part'));
    final result = await JmRecombine.recombineToFile(source,
        epsId: '100',
        scrambleId: kJmScrambleId,
        pictureName: 'original',
        originalExtension: '.webp',
        stagingPath: staging.path);
    expect(result.length, source.length);
    expect(result.extension, '.webp');
    expect(await staging.readAsBytes(), source);
  });

  test('commitDownloadStreamFile refuses empty/short staging and cleans up',
      () async {
    final directory = await root.createTemp('commit-contract-');
    final staging = File(p.join(directory.path, 'page.part'));
    final target = File(p.join(directory.path, 'page.png'));

    Matcher incomplete() => throwsA(isA<FormatException>()
        .having((error) => error.message, 'message', '下载内容不完整，请重试'));

    await staging.writeAsBytes(const []);
    await expectLater(
        commitDownloadStreamFile(
            staging: staging,
            target: target,
            expectedLength: 1,
            checkCancelled: () {}),
        incomplete());
    expect(await staging.exists(), isFalse);
    expect(await target.exists(), isFalse);

    await staging.writeAsBytes(const [1, 2]);
    await expectLater(
        commitDownloadStreamFile(
            staging: staging,
            target: target,
            expectedLength: 3,
            checkCancelled: () {}),
        incomplete());
    expect(await staging.exists(), isFalse);
    expect(await target.exists(), isFalse);

    await staging.writeAsBytes(const [1, 2, 3]);
    await expectLater(
        commitDownloadStreamFile(
            staging: staging,
            target: target,
            expectedLength: 3,
            checkCancelled: () => throw StateError('cancelled')),
        throwsA(isA<StateError>()));
    expect(await staging.exists(), isFalse);
    expect(await target.exists(), isFalse);

    expect(await Directory(directory.path).list().toList(), isEmpty);
  });

  test('commitDownloadStreamFile publishes a complete staging file', () async {
    final directory = await root.createTemp('commit-success-');
    final staging = File(p.join(directory.path, 'page.part'));
    final target = File(p.join(directory.path, 'page.png'));
    await staging.writeAsBytes(const [7, 8, 9]);
    await commitDownloadStreamFile(
        staging: staging,
        target: target,
        expectedLength: 3,
        checkCancelled: () {});
    expect(await staging.exists(), isFalse);
    expect(await target.readAsBytes(), const [7, 8, 9]);
  });

  test('JM passthrough keeps the original extension and never invents png/jpg',
      () async {
    final fixture = await serve((_, __) => HttpImageReply(png));
    Future<Res<List<String>>> loader(
            String _, String __, int ___, String ____) async =>
        Res([fixture.url('/1.webp')]);
    final manager = OnlineDownloadManager.forTesting(
        downloadRoot: root.path, imageDio: dio(), chapterLoader: loader);
    managers.add(manager);
    const comic = JmComicInfo(
        id: '41',
        title: 'Passthrough extension',
        authors: [],
        description: '',
        likes: 0,
        views: 0,
        comments: 0,
        tags: [],
        works: [],
        actors: [],
        series: {1: '100'},
        epNames: ['One'],
        isFavourite: false,
        isLiked: false,
        coverUrl: '',
        relatedComics: []);
    expect((await manager.enqueueJm(comic)).success, isTrue);
    final task = manager.tasks.single;
    await waitTask(manager, task);
    expect(task.completed, isTrue);
    expect(task.error, isNull);
    final chapter = p.join(root.path, comic.title, '1');
    expect(await File(p.join(chapter, '1.webp')).readAsBytes(), png);
    expect(await File(p.join(chapter, '1.png')).exists(), isFalse);
    expect(await File(p.join(chapter, '1.jpg')).exists(), isFalse);
    expect(
        await Directory(chapter)
            .list()
            .where((entity) => entity.path.endsWith('.part'))
            .toList(),
        isEmpty);
  });

  test('JM chapter isolation completes later chapters and reports page scope',
      () async {
    final fixture = await serve((_, __) => HttpImageReply(png));
    Future<Res<List<String>>> loader(
            String _, String __, int chapter, String ____) async =>
        Res([
          fixture.url(chapter == 1 ? '/boom.png' : '/ok${chapter + 1}.png')
        ]);
    var fail = true;
    final manager = OnlineDownloadManager.forTesting(
      downloadRoot: root.path,
      imageDio: dio(),
      chapterLoader: loader,
      jmRecombiner: (bytes,
          {required epsId,
          required scrambleId,
          required pictureName,
          required originalExtension,
          required stagingPath,
          required encoding,
          StreamImageAbortSignal? abortSignal}) async {
        if (fail && pictureName == 'boom') {
          throw const JmRecombineLimit('jm-recombine-budget',
              encodedBytes: 1939432,
              width: 3000,
              height: 3600,
              estimatedWorkingBytes: 134117464,
              limitStage: 'decode',
              encoding: JmDownloadImageEncoding.losslessPng);
        }
        return JmRecombine.recombineToFile(bytes,
            epsId: epsId,
            scrambleId: scrambleId,
            pictureName: pictureName,
            originalExtension: originalExtension,
            stagingPath: stagingPath,
            encoding: encoding,
            abortSignal: abortSignal);
      },
    );
    managers.add(manager);
    const comic = JmComicInfo(
        id: '41',
        title: 'Isolated chapters',
        authors: [],
        description: '',
        likes: 0,
        views: 0,
        comments: 0,
        tags: [],
        works: [],
        actors: [],
        series: {1: '501', 2: '220981', 3: '501'},
        epNames: ['First', 'Refused', 'Third'],
        isFavourite: false,
        isLiked: false,
        coverUrl: '',
        relatedComics: []);
    expect((await manager.enqueueJm(comic)).success, isTrue);
    final task = manager.tasks.single;
    await waitTask(manager, task, timeout: const Duration(seconds: 30));
    expect(task.completed, isFalse);
    expect(task.completedChapters, {0, 2});
    // No `Exception: ` prefix and no second `第2章` from the aggregator.
    expect(task.error, startsWith('第2章 第1页：JM 图片重组'));
    expect(task.error, isNot(contains('Exception: 第2章')));
    expect(task.error, contains('jm-recombine-budget'));
    expect(task.error, contains('estimatedWorkingBytes'));
    expect(task.error, contains('"width":3000'));
    expect(task.error, contains('"height":3600'));
    expect(task.error, contains('"maximumWorkingBytes":134217728'));
    // A deterministic refusal is not replayed in the same run: each chapter is
    // requested exactly once (the failed page included).
    expect(fixture.requests.map((uri) => uri.path),
        ['/ok1.png', '/boom.png', '/ok3.png']);
    // Two committed chapters out of three requested; the refused chapter is
    // never counted as complete, so the denominator stays the request count.
    expect(task.progress, closeTo(2 / 3, 1e-9));
    final book = p.join(root.path, comic.title);
    final first = File(p.join(book, '1', '1.png'));
    final firstHash = sha256.convert(await first.readAsBytes());
    expect(await File(p.join(book, '3', '1.png')).exists(), isTrue);
    expect(await Directory(p.join(book, '2')).list().toList(), isEmpty,
        reason: 'no scrambled original, .part or partial output may survive');

    fixture.requests.clear();
    fail = false;
    manager.retry(task.id);
    await waitTask(manager, task, timeout: const Duration(seconds: 30));
    expect(task.completed, isTrue);
    expect(task.error, isNull);
    expect(task.completedChapters, {0, 1, 2});
    expect(fixture.requests.map((uri) => uri.path), ['/boom.png'],
        reason:
            'retry re-downloads only the missing page of the failed chapter');
    expect(sha256.convert(await first.readAsBytes()), firstHash);
    expect(await File(p.join(book, '2', '1.png')).exists(), isTrue);
  });

  test('JM new tasks snapshot the default JPEG and publish a real .jpg page',
      () async {
    final previous = appdata.settings[jmDownloadImageEncodingSettingIndex];
    appdata.settings[jmDownloadImageEncodingSettingIndex] =
        Appdata().settings[jmDownloadImageEncodingSettingIndex];
    addTearDown(
        () => appdata.settings[jmDownloadImageEncodingSettingIndex] = previous);
    expect(appdata.settings[jmDownloadImageEncodingSettingIndex],
        defaultJmDownloadImageEncoding.value);
    expect(defaultJmDownloadImageEncoding, JmDownloadImageEncoding.legacyJpeg);
    final fixture = await serve((_, __) => HttpImageReply(png));
    Future<Res<List<String>>> loader(
            String _, String __, int ___, String ____) async =>
        Res([fixture.url('/page.png')]);
    final manager = OnlineDownloadManager.forTesting(
        downloadRoot: root.path, imageDio: dio(), chapterLoader: loader);
    managers.add(manager);
    const comic = JmComicInfo(
        id: '41',
        title: 'Default JPEG fixture',
        authors: [],
        description: '',
        likes: 0,
        views: 0,
        comments: 0,
        tags: [],
        works: [],
        actors: [],
        series: {1: '220981'},
        epNames: ['One'],
        isFavourite: false,
        isLiked: false,
        coverUrl: '',
        relatedComics: []);
    expect((await manager.enqueueJm(comic)).success, isTrue);
    final task = manager.tasks.single;
    expect(task.jmImageEncoding, JmDownloadImageEncoding.legacyJpeg,
        reason: 'a new task must snapshot the JPEG settings default');
    await manager.persistQueue();
    final queued = jsonDecode(
            await File(p.join(root.path, 'download_queue.json')).readAsString())
        as List;
    expect(queued.single['jmImageEncoding'], 'jpeg-original100');
    await waitTask(manager, task, timeout: const Duration(seconds: 60));
    expect(task.completed, isTrue);
    expect(task.error, isNull);
    final chapter = p.join(root.path, comic.title, '1');
    final file = File(p.join(chapter, '1.jpg'));
    expect(await file.exists(), isTrue,
        reason: 'the default JPEG encoding must publish .jpg, not .png');
    final bytes = await file.readAsBytes();
    expect(img.decodeJpg(bytes), isNotNull);
    expect(img.decodeImage(bytes), isNotNull);
    expect(await File(p.join(chapter, '1.png')).exists(), isFalse);
    expect(
        await Directory(chapter)
            .list()
            .where((entity) => entity.path.endsWith('.part'))
            .toList(),
        isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
      'JM in-flight default JPEG task ignores a later PNG setting and keeps bytes',
      () async {
    final previous = appdata.settings[jmDownloadImageEncodingSettingIndex];
    appdata.settings[jmDownloadImageEncodingSettingIndex] =
        Appdata().settings[jmDownloadImageEncodingSettingIndex];
    addTearDown(
        () => appdata.settings[jmDownloadImageEncodingSettingIndex] = previous);
    final fixture = await serve((_, __) => HttpImageReply(png));
    Future<Res<List<String>>> loader(
            String _, String __, int ___, String ____) async =>
        Res([fixture.url('/page.png')]);
    final manager = OnlineDownloadManager.forTesting(
        downloadRoot: root.path, imageDio: dio(), chapterLoader: loader);
    managers.add(manager);
    manager.pauseAll();
    const comic = JmComicInfo(
        id: '41',
        title: 'In-flight JPEG fixture',
        authors: [],
        description: '',
        likes: 0,
        views: 0,
        comments: 0,
        tags: [],
        works: [],
        actors: [],
        series: {1: '220981'},
        epNames: ['One'],
        isFavourite: false,
        isLiked: false,
        coverUrl: '',
        relatedComics: []);
    expect((await manager.enqueueJm(comic)).success, isTrue);
    final task = manager.tasks.single;
    expect(task.jmImageEncoding, JmDownloadImageEncoding.legacyJpeg);
    await manager.persistQueue();
    // The user switches to PNG after the task was queued.
    appdata.settings[jmDownloadImageEncodingSettingIndex] =
        JmDownloadImageEncoding.losslessPng.value;
    final restarted = OnlineDownloadManager.forTesting(
        downloadRoot: root.path, imageDio: dio(), chapterLoader: loader);
    managers.add(restarted);
    await restarted.loadQueue(strict: true);
    final resumed = restarted.tasks.single;
    expect(resumed.jmImageEncoding, JmDownloadImageEncoding.legacyJpeg,
        reason: 'restart/resume must read the task snapshot, not the setting');
    restarted.resumeAll();
    await waitTask(restarted, resumed, timeout: const Duration(seconds: 60));
    expect(resumed.completed, isTrue);
    expect(resumed.error, isNull);
    final chapter = p.join(root.path, comic.title, '1');
    final file = File(p.join(chapter, '1.jpg'));
    final bytes = await file.readAsBytes();
    expect(img.decodeJpg(bytes), isNotNull);
    expect(await File(p.join(chapter, '1.png')).exists(), isFalse);
    final existingHash = sha256.convert(bytes);
    await restarted.persistQueue();
    fixture.requests.clear();
    expect((await restarted.enqueueJm(comic)).success, isTrue);
    expect(fixture.requests, isEmpty,
        reason: 'the existing .jpg page must be detected and skipped');
    expect(sha256.convert(await file.readAsBytes()), existingHash);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('settings[79]=16 clamps JM pages below the shared 8-slot queue',
      () async {
    final previous = appdata.settings[79];
    appdata.settings[79] = '16';
    addTearDown(() => appdata.settings[79] = previous);
    final fixture = await serve((_, __) => HttpImageReply(png));
    Future<Res<List<String>>> loader(
            String _, String __, int ___, String ____) async =>
        Res([
          for (var page = 1; page <= 10; page++) fixture.url('/p$page.png'),
        ]);
    var active = 0, maximumActive = 0;
    final manager = OnlineDownloadManager.forTesting(
      downloadRoot: root.path,
      imageDio: dio(),
      chapterLoader: loader,
      jmRecombiner: (bytes,
          {required epsId,
          required scrambleId,
          required pictureName,
          required originalExtension,
          required stagingPath,
          required encoding,
          StreamImageAbortSignal? abortSignal}) async {
        active++;
        maximumActive = math.max(maximumActive, active);
        try {
          // Hold the page while other pages try to enter the same shared lane.
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return await JmRecombine.recombineToFile(bytes,
              epsId: epsId,
              scrambleId: scrambleId,
              pictureName: pictureName,
              originalExtension: originalExtension,
              stagingPath: stagingPath,
              encoding: encoding,
              abortSignal: abortSignal);
        } finally {
          active--;
        }
      },
    );
    managers.add(manager);
    const comic = JmComicInfo(
        id: '41',
        title: 'Page concurrency clamp',
        authors: [],
        description: '',
        likes: 0,
        views: 0,
        comments: 0,
        tags: [],
        works: [],
        actors: [],
        series: {1: '220981'},
        epNames: ['Ten pages'],
        isFavourite: false,
        isLiked: false,
        coverUrl: '',
        relatedComics: []);
    expect((await manager.enqueueJm(comic)).success, isTrue);
    final task = manager.tasks.single;
    await waitTask(manager, task, timeout: const Duration(seconds: 60));
    expect(task.completed, isTrue);
    expect(task.error, isNull);
    expect(maximumActive, greaterThan(1));
    expect(maximumActive, lessThanOrEqualTo(7),
        reason: 'JM pages must leave one slot for the shared reader lane');
    final chapter = p.join(root.path, comic.title, '1');
    for (var page = 1; page <= 10; page++) {
      expect(await File(p.join(chapter, '$page.png')).exists(), isTrue,
          reason: 'page $page must be committed');
    }
    expect(
        await Directory(p.join(root.path, comic.title))
            .list(recursive: true)
            .where((entity) => entity.path.endsWith('.part'))
            .toList(),
        isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
      'JM task snapshots the recombine memory ceiling and old queues fall back to 128',
      () async {
    final saved = appdata.settings[jmRecombineMemorySettingIndex];
    addTearDown(() => appdata.settings[jmRecombineMemorySettingIndex] = saved);
    appdata.settings[jmRecombineMemorySettingIndex] = '192';
    final manager = OnlineDownloadManager.forTesting(
      downloadRoot: root.path,
      imageDio: dio(),
      // Stop before any page request: this test only exercises queue metadata.
      chapterLoader: (_, __, ___, ____) async =>
          const Res<List<String>>.error('queue metadata fixture'),
    );
    managers.add(manager);
    // Pause before enqueue so the task never starts: this test only exercises
    // queue metadata, and no runner may enqueue a late _saveQueue that would
    // overwrite the legacy item written below.
    manager.pauseAll();
    await manager.persistQueue();
    expect((await manager.enqueueJm(_jm())).success, isTrue);
    final task = manager.tasks.single;
    expect(task.jmRecombineMemoryLimit, JmRecombineMemoryLimit.mib192);
    // Switching the setting must not rewrite an already queued task.
    appdata.settings[jmRecombineMemorySettingIndex] = '256';
    expect(task.jmRecombineMemoryLimit, JmRecombineMemoryLimit.mib192);

    await manager.persistQueue();
    final queueFile = File(p.join(root.path, 'download_queue.json'));
    final list = jsonDecode(await queueFile.readAsString()) as List;
    final item = Map<String, dynamic>.from(list.single as Map);
    expect(item['jmRecombineMemoryLimit'], '192');

    // A legacy queue item has no field: restart must resolve 128, never the
    // current setting (which is 256 here). The original manager stays paused
    // and untouched after the enqueue save, so nothing can overwrite this file.
    item.remove('jmRecombineMemoryLimit');
    await queueFile.writeAsString(jsonEncode([item]));

    final restarted = OnlineDownloadManager.forTesting(
        downloadRoot: root.path, imageDio: dio());
    managers.add(restarted);
    await restarted.loadQueue(strict: true);
    expect(restarted.tasks.single.jmRecombineMemoryLimit,
        JmRecombineMemoryLimit.mib128);
  });
}
