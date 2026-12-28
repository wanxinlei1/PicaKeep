import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/ai_cover_loader.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/derived_image_store.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/image_pipeline/image_work_scheduler.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/komiic_network/komiic_network.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';
import 'package:sqlite3/open.dart';

import 'support/image_disk_quota_fixture.dart';

class _CoverAdapter implements HttpClientAdapter {
  _CoverAdapter(this.fetchBody);
  final Future<ResponseBody> Function(RequestOptions, Future<void>?) fetchBody;
  @override
  Future<ResponseBody> fetch(RequestOptions options,
          Stream<Uint8List>? requestStream, Future<void>? cancelFuture) =>
      fetchBody(options, cancelFuture);
  @override
  void close({bool force = false}) {}
}

Object _detail(String key, {String? url}) {
  switch (key) {
    case 'picacg':
      return PicacgComicItem.fromApi(json: {
        '_id': '00112233445566778899aabb',
        'title': 'neutral',
        'thumb': {
          'fileServer': url ?? 'https://img.example.com',
          'path': 'cover.png'
        },
      }, eps: [], recommendation: []);
    case 'jm':
      return JmComicInfo(
          id: '123',
          title: 'neutral',
          authors: [],
          description: '',
          likes: 0,
          views: 0,
          comments: 0,
          tags: [],
          works: [],
          actors: [],
          series: {},
          epNames: [],
          isFavourite: false,
          isLiked: false,
          coverUrl: url ?? 'https://cdn.example.com/media/albums/123_3x4.jpg',
          relatedComics: []);
    case 'ehentai':
      return Gallery(
          'neutral',
          'Manga',
          '',
          '',
          0,
          null,
          url ?? 'https://s.exhentai.org/a/cover.png',
          {},
          [],
          null,
          false,
          'https://exhentai.org/g/123/abc123/',
          '1',
          20,
          [],
          'png',
          10,
          null);
    case 'nhentai':
      return NhentaiComic(
          '123',
          'neutral',
          '',
          url ?? 'https://t.nhentai.net/galleries/1/cover.png',
          {},
          false,
          [],
          [],
          '');
    case 'pixiv':
      return PixivComicInfo(
          id: '123',
          title: 'neutral',
          author: '',
          authorId: '',
          coverUrl: url ?? 'https://i.pximg.net/cover.png',
          tags: [],
          description: '',
          pageCount: 1,
          illustType: 0,
          likeCount: 0,
          viewCount: 0,
          width: 1,
          height: 1,
          isOriginal: false,
          createDate: '',
          uploadDate: '',
          userId: '');
    case 'komiic':
      return KomiicComicInfo(
          id: '123',
          title: 'neutral',
          coverUrl: url ?? 'https://komiic.com/api/image/cover',
          authors: [],
          tags: [],
          description: '',
          status: '',
          year: '',
          updateTime: '',
          views: 0,
          monthViews: 0,
          favoriteCount: 0,
          chapters: [],
          recommendations: []);
    default:
      throw StateError(key);
  }
}

Uint8List _png(int width, int height) {
  final image = img.Image(width: width, height: height, numChannels: 4);
  img.fill(image, color: img.ColorRgba8(12, 34, 56, 255));
  return Uint8List.fromList(img.encodePng(image));
}

Uint8List _overPixelHeader(Uint8List original) {
  final bytes = Uint8List.fromList(original);
  final data = ByteData.sublistView(bytes);
  data.setUint32(16, 5000, Endian.big);
  data.setUint32(20, 4000, Endian.big);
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  late ImageDiskQuota quota;
  final previousQuota = ImageDiskQuota.overrideForTesting;
  final previousJar = SingleInstanceCookieJar.instance;
  late SingleInstanceCookieJar nhJar;
  var serial = 0;
  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('pk_ai_cover_');
    await App.init(
        dataPathOverride: p.join(workspace.path, 'data'),
        cachePathOverride: p.join(workspace.path, 'cache'));
    quota = installTaskDiskQuota(() => [workspace.path]);
    SingleInstanceCookieJar.instance = null;
    nhJar = SingleInstanceCookieJar(p.join(workspace.path, 'nh.db'));
    NhentaiNetwork().cookieJar = nhJar;
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
  });
  setUp(() {
    appdata.settings = List.from(Appdata().settings);
    for (final source in ComicSource.sources) {
      source.data
        ..remove('token')
        ..remove('account')
        ..remove('uid');
    }
    aiCoverByteLoaderForTesting = null;
    aiCoverImageManagerForTesting = null;
    serial++;
  });
  tearDownAll(() async {
    aiCoverByteLoaderForTesting = null;
    aiCoverImageManagerForTesting = null;
    expect(ImageWorkScheduler.shared.activeCount, 0);
    expect(ImageWorkScheduler.shared.reservedBytes, 0);
    EhNetwork().cookieJar.dispose();
    PixivNetwork().cookieJar.dispose();
    nhJar.dispose();
    NhentaiNetwork().cookieJar = previousJar;
    SingleInstanceCookieJar.instance = previousJar;
    // A rejected cover can finish its scheduler job before the cancelled raw
    // cache writer closes/removes .part. Completed cache files also retain a
    // five-second publication lease whose release queues a disk reservation
    // abort. Draining only the current quota tail misses those later releases.
    final cleanupDeadline = DateTime.now().add(const Duration(seconds: 10));
    while ((ImageTemporaryPool.shared.reservedBytes != 0 ||
            quota.pendingCount != 0 ||
            quota.pendingOperations != 0) &&
        DateTime.now().isBefore(cleanupDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await quota.drain();
    expect(ImageTemporaryPool.shared.reservedBytes, 0,
        reason:
            'Cancelled cover cache IO must settle before removing its root');
    expect(quota.pendingCount, 0,
        reason: 'Every owned cache publication lease must finish releasing');
    expect(quota.pendingOperations, 0);
    expect(
        await Directory(App.cachePath)
            .list(recursive: true)
            .where((entity) => entity.path.endsWith('.part'))
            .toList(),
        isEmpty,
        reason: 'Failed cover transport must not leave incomplete cache files');
    ImageDiskQuota.overrideForTesting = previousQuota;
    await workspace.delete(recursive: true);
  });

  OnlineImageManager transport(
      Future<ResponseBody> Function(RequestOptions, Future<void>?) respond) {
    final dio = Dio()..httpClientAdapter = _CoverAdapter(respond);
    addTearDown(() => dio.close(force: true));
    return aiCoverImageManagerForTesting = OnlineImageManager.forTesting(dio);
  }

  ResponseBody body(Uint8List bytes) =>
      ResponseBody.fromBytes(bytes, 200, headers: {
        Headers.contentTypeHeader: ['image/png'],
        Headers.contentLengthHeader: ['${bytes.length}']
      });

  for (final key in ['picacg', 'jm', 'ehentai', 'nhentai', 'pixiv', 'komiic']) {
    test('$key true detail → real bounded transport/header → PNG pixels',
        () async {
      final seen = <RequestOptions>[];
      final input = _png(12, 6);
      transport((options, _) async {
        seen.add(options);
        return body(input);
      });
      EhNetwork().cookieJar.saveFromResponse(Uri.parse('https://exhentai.org/'),
          [Cookie('ipb_member_id', 'neutral-ex-account')]);
      EhNetwork().cookieJar.saveFromResponse(Uri.parse('https://e-hentai.org/'),
          [Cookie('ipb_member_id', 'neutral-public-account')]);
      appdata.settings[20] = '0';
      final request = AiCoverRequest.fromDetail(_detail(key));
      final loaded = await loadAiCover(request);
      expect(loaded.request, same(request));
      expect(loaded.request.isCurrent, isTrue);
      expect(loaded.mimeType, 'image/png');
      expect([loaded.width, loaded.height], [12, 6]);
      final decoded = img.decodePng(loaded.bytes)!;
      expect([
        decoded.getPixel(3, 2).r,
        decoded.getPixel(3, 2).g,
        decoded.getPixel(3, 2).b
      ], [
        12,
        34,
        56
      ]);
      expect(seen.single.followRedirects, isFalse);
      final headers = seen.single.headers;
      switch (key) {
        case 'picacg':
          expect(headers['user-agent'], 'okhttp/3.8.1');
          expect(headers['image-quality'], 'original');
        case 'jm':
          expect(headers['Referer'], 'https://localhost/');
          expect(headers['X-Requested-With'], 'com.example.app');
        case 'ehentai':
          expect(seen.single.uri.host, 'ehgt.org');
          expect(headers['Referer'], 'https://exhentai.org');
          expect(headers['Cookie'], contains('neutral-ex-account'));
          expect(headers['Cookie'], isNot(contains('neutral-public-account')));
        case 'nhentai':
          expect(headers['Referer'], 'https://nhentai.net/');
        case 'pixiv':
          expect(headers['Referer'], 'https://www.pixiv.net/');
          expect(headers['User-Agent'], PixivNetwork.pixivWebUA);
        case 'komiic':
          expect(headers['Referer'], 'https://komiic.com/');
          expect(headers['User-Agent'], KomiicNetwork.komiicUA);
      }
      if (key != 'ehentai') {
        expect(headers.keys.any((h) => h.toLowerCase() == 'cookie'), isFalse);
        expect(headers.keys.any((h) => h.toLowerCase() == 'authorization'),
            isFalse);
      }
    });
  }

  test(
      'real descriptor first frame shrinks to1024 without upscaling small cover',
      () async {
    transport((_, __) async => body(_png(2048, 1024)));
    final image = await loadAiCover(AiCoverRequest.fromDetail(
        _detail('pixiv', url: 'https://i.pximg.net/large-$serial.png')));
    expect([image.width, image.height], [1024, 512]);
    expect(img.decodePng(image.bytes)!.getPixel(512, 256).r, 12);
  });

  test(
      'real Flutter descriptor refuses forged >16Mp header before pixel decode',
      () async {
    transport((_, __) async => body(_overPixelHeader(_png(1, 1))));
    await expectLater(
        loadAiCover(AiCoverRequest.fromDetail(
            _detail('pixiv', url: 'https://i.pximg.net/bomb-$serial.png'))),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'reason', contains('16Mp'))));
  });

  test('real transport rejects8MiB header before growing image buffers',
      () async {
    transport((_, __) async => ResponseBody.fromBytes([1], 200,
        headers: {
          Headers.contentLengthHeader: ['${(8 << 20) + 1}']
        }));
    await expectLater(
        loadAiCover(AiCoverRequest.fromDetail(
            _detail('pixiv', url: 'https://i.pximg.net/oversize-$serial.png'))),
        throwsA(anything));
  });

  test('no-redirect policy cannot reuse a redirect-enabled cached cover',
      () async {
    var requests = 0;
    final bytes = _png(2, 1);
    final images = transport((options, _) async {
      requests++;
      return options.followRedirects
          ? body(bytes)
          : ResponseBody.fromBytes([], 302,
              headers: {
                'location': ['https://other.example.com/secret']
              });
    });
    final url = 'https://ehgt.org/redirect-$serial.png';
    final first = await images.getImage(url,
        cacheIdentity: 'same', maximumBytes: 8 << 20);
    await first.stream.drain<void>();
    await expectLater(
        images.getImage(url,
            cacheIdentity: 'same',
            maximumBytes: 8 << 20,
            followRedirects: false),
        throwsA(isA<DioException>()));
    expect(requests, 2);
  });

  test('stopped pending-header real transport receives cancellation', () async {
    final started = Completer<void>();
    final canceled = Completer<void>();
    transport((options, cancel) async {
      started.complete();
      await cancel;
      canceled.complete();
      throw DioException(
          requestOptions: options, type: DioExceptionType.cancel);
    });
    final abort = StreamImageAbortSignal();
    final read = loadAiCover(
        AiCoverRequest.fromDetail(
            _detail('pixiv', url: 'https://i.pximg.net/cancel-$serial.png')),
        abortSignal: abort);
    final assertion = expectLater(read, throwsA(anything));
    await started.future;
    abort.abort();
    await assertion;
    await canceled.future;
    await Future<void>.delayed(Duration.zero);
  });

  test('account cookie changes in flight reject late cover pixels', () async {
    final started = Completer<void>();
    final resume = Completer<void>();
    transport((_, __) async {
      started.complete();
      await resume.future;
      return body(_png(2, 1));
    });
    final request = AiCoverRequest.fromDetail(
        _detail('pixiv', url: 'https://i.pximg.net/account-$serial.png'));
    final read = loadAiCover(request);
    final assertion = expectLater(read, throwsA(isA<StateError>()));
    await started.future;
    PixivNetwork().cookieJar.saveFromResponse(
        Uri.parse(PixivNetwork.pixivWebBase),
        [Cookie(PixivNetwork.phpSessIdCookieName, 'neutral-second-account')]);
    expect(request.isCurrent, isFalse);
    resume.complete();
    await assertion;
  });

  test('scope captures pre-detail cookie and disable/re-enable changes', () {
    final scope = AiCoverScope.capture('ehentai',
        galleryLink: 'https://exhentai.org/g/123/abc123/');
    expect(scope.isCurrent, isTrue);
    EhNetwork().cookieJar.saveFromResponse(Uri.parse('https://exhentai.org/'),
        [Cookie('ipb_pass_hash', 'neutral-new-account')]);
    expect(scope.isCurrent, isFalse);
    final generation = AiCoverScope.capture('jm');
    ComicSource.notifyAvailabilityChanged('jm');
    expect(generation.isCurrent, isFalse);
  });

  test('disabled source or invalid model/URL starts zero transport requests',
      () async {
    var calls = 0;
    transport((_, __) async {
      calls++;
      return body(_png(2, 1));
    });
    final request = AiCoverRequest.fromDetail(_detail('pixiv'));
    final settings = ComicSourceSettings.fromSettings(appdata.settings);
    settings.enabled['pixiv'] = false;
    settings.writeTo(appdata.settings);
    expect(request.isCurrent, isFalse);
    await expectLater(loadAiCover(request), throwsA(isA<StateError>()));
    expect(
        () => AiCoverRequest.fromDetail({'coverUrl': 'https://example.com/'}),
        throwsStateError);
    for (final url in [
      'file:///secret',
      'https://127.0.0.1/image',
      'https://user:pass@example.com/a',
      'https://host.local/a',
      'https://host.local./a'
    ]) {
      expect(() => AiCoverRequest.fromDetail(_detail('jm', url: url)),
          throwsStateError);
    }
    expect(
        () => AiCoverRequest.fromDetail(
            _detail('ehentai', url: 'https://evil.example.com/a')),
        throwsStateError);
    for (final link in [
      'https://evil.example.com/g/123/abc/',
      'https://exhentai.org/account',
      'https://exhentai.org/g/123/abc/?next=evil'
    ]) {
      expect(() => validateAiEhGalleryLink(link), throwsStateError);
    }
    expect(calls, 0);
  });
}
