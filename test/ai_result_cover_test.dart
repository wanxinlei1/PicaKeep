import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/ai_result_cover.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/ai_result_cover.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/pages/ai/ai_chat_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/image_disk_quota_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handle);
  final Future<ResponseBody> Function(RequestOptions) handle;
  @override
  Future<ResponseBody> fetch(RequestOptions options,
          Stream<Uint8List>? requestStream, Future<void>? cancelFuture) =>
      handle(options);
  @override
  void close({bool force = false}) {}
}

final class _GateDatabaseIO extends IOOverrides {
  _GateDatabaseIO(this.database);
  final String database;
  final entered = Completer<void>(), release = Completer<void>();
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return p.equals(path, database) ? _GateDatabaseFile(file, this) : file;
  }
}

class _GateDatabaseFile implements File {
  _GateDatabaseFile(this.file, this.gate);
  final File file;
  final _GateDatabaseIO gate;
  @override
  String get path => file.path;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<FileStat> stat() => file.stat();
  @override
  Future<Uint8List> readAsBytes() async {
    final snapshot = await file.readAsBytes();
    if (!gate.entered.isCompleted) {
      gate.entered.complete();
      await gate.release.future;
    }
    return snapshot;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
      'Unexpected database operation: ${invocation.memberName}');
}

AiResultItem _item(String id, {String source = 'jm', String cover = ''}) =>
    AiResultItem(
        id: id,
        title: id,
        author: '',
        coverUrl: cover,
        source: source,
        tags: const [],
        availability: const {});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  final savedQuota = ImageDiskQuota.overrideForTesting;
  final savedMode = managedDataSourceMode;
  final savedSources = List<ComicSource>.of(ComicSource.sources);
  late Directory workspace;
  final covers = <String, File>{};
  const metadataUrl = 'https://example.com/metadata-cover.jpg';

  Future<void> addDownload(String id, String source, String workId) async {
    final directory = await Directory(p.join(appdata.settings[22], id))
        .create(recursive: true);
    covers[id] = await File(p.join(directory.path, 'cover.png')).writeAsBytes(
        base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='));
    final db = sqlite3.open(p.join(appdata.settings[22], 'download.db'));
    try {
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
    } finally {
      db.dispose();
    }
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('ai_result_cover_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    setManagedDataRootOverride(workspace.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[22] = p.join(workspace.path, 'downloads');
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    await Directory(appdata.settings[22]).create(recursive: true);
    final db = sqlite3.open(p.join(appdata.settings[22], 'download.db'));
    db.execute('CREATE TABLE download(id TEXT PRIMARY KEY,title TEXT,'
        'subtitle TEXT,time INT,directory TEXT,size REAL,json TEXT)');
    db.dispose();
    await addDownload('jm123', 'jm', '123');
    await addDownload('123', 'pixiv', '123');
    await addDownload('pixiv321', 'pixiv', '321');
    await addDownload('komiic789', 'Komiic', '789');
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

  test('首次进入AI前索引已加载，随后下载的作品仍会重新定位', () async {
    expect(LocalLibraryManager().isLoaded, isTrue);
    expect(LocalLibraryManager().findCachedById('jm776'), isNull);
    await addDownload('jm776', 'jm', '776');
    App.notifyLocalDataChanged();
    final provider = await resolveAiResultCover(_item('776'));
    expect((provider as FileImage).file.path, covers['jm776']!.path);
  });

  test('读取真实旧聊天存档，缺封面和失效路径都重新定位已下载作品', () async {
    final dir = await Directory(p.join(App.dataPath, 'ai_conversations'))
        .create(recursive: true);
    await File(p.join(dir.path, 'old-list.json')).writeAsString(jsonEncode({
      'version': 2,
      'displayMessages': [
        {
          'type': 'resultList',
          'text': '旧清单',
          'toolData': {
            'items': [
              {'id': '123', 'title': 'JM', 'source': 'jm'},
              {
                'id': '321',
                'title': 'Pixiv',
                'source': 'pixiv',
                'coverUrl': p.join(workspace.path, 'moved', 'cover.png')
              },
              {'id': '789', 'title': 'Komiic', 'source': 'Komiic'},
            ]
          },
        }
      ],
    }));
    final data = (await AiConversationStore.loadConversation('old-list'))!;
    final message = AiConversationStore.deserializeAiChatMessage(
        Map<String, dynamic>.from((data['displayMessages'] as List).single));
    final items = AiResultItem.fromToolData(message.toolData);
    for (var i = 0; i < items.length; i++) {
      final provider = await resolveAiResultCover(items[i]);
      expect((provider as FileImage).file.path,
          covers[['jm123', 'pixiv321', 'komiic789'][i]]!.path);
    }
  });

  test('未知来源不因同号下载而错配，也不使用错误源元数据', () async {
    expect(await resolveAiResultCover(_item('123', source: '')), isNull);
    expect(await resolveAiResultCover(_item('123', source: 'unavailable')),
        isNull);
    expect(await resolveAiResultCover(_item('321', source: 'jm')), isNull);
    final local = LocalLibraryManager().findCachedById('jm123')!;
    final exact = await resolveAiResultCover(_item(local.id, source: ''));
    expect((exact as FileImage).file.path, covers['jm123']!.path);
  });

  test('在线兜底使用来源鉴权头和磁盘缓存，账号头变化不会命中旧身份', () async {
    var cookie = 'first-secret';
    var headerRequests = 0;
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
        key: 'pixiv',
        name: 'fixture',
        imageHeadersBuilder: (_) {
          headerRequests++;
          return {'Referer': 'https://www.pixiv.net/', 'Cookie': cookie};
        },
      ));
    final item = _item('999', source: 'pixiv', cover: metadataUrl);
    final first = await resolveAiResultCover(item) as StreamImageProvider;
    cookie = 'second-secret';
    final second = await resolveAiResultCover(item) as StreamImageProvider;
    expect(headerRequests, 2);
    expect(first.cacheRawBytes, isFalse);
    expect(first.loadWithProgress, isNotNull);
    expect(first.key, isNot(second.key));
    expect(first.key, isNot(contains('first-secret')));
    await resolveAiResultCover(_item('321', source: 'pixiv'));
    expect(headerRequests, 2, reason: '本地命中不需要在线源和鉴权');
  });

  test('存档清单在下载落库通知后改用本地文件，无需重进或手动刷新', () async {
    final item = _item('777');
    expect(await resolveAiResultCover(item), isNull);
    await addDownload('jm777', 'jm', '777');
    App.notifyLocalDataChanged();
    final results = await Future.wait([
      resolveAiResultCover(item),
      resolveAiResultCover(item),
    ]);
    for (final provider in results) {
      expect((provider as FileImage).file.path, covers['jm777']!.path);
    }
  });

  test('本地文件被移除时可从同作品元数据按需恢复在线封面', () async {
    await covers['komiic789']!.delete();
    final provider = await resolveAiResultCover(_item('789', source: 'komiic'));
    expect(provider, isA<StreamImageProvider>());
    expect((provider as StreamImageProvider).key, contains(metadataUrl));
  });

  test('旧扫描持有旧数据库快照时，通知后的封面等待并重新扫描', () async {
    final gate = _GateDatabaseIO(p.join(appdata.settings[22], 'download.db'));
    final oldScan = IOOverrides.runWithIOOverrides(
        () => LocalLibraryManager().refresh(), gate);
    await gate.entered.future.timeout(const Duration(seconds: 5));
    try {
      await addDownload('jm779', 'jm', '779');
      App.notifyLocalDataChanged();
      final ready = resolveAiResultCover(_item('779'));
      gate.release.complete();
      await oldScan;
      final provider = await ready;
      expect((provider as FileImage).file.path, covers['jm779']!.path);
    } finally {
      if (!gate.release.isCompleted) gate.release.complete();
      await oldScan;
    }
  });

  test('AI存档声称EH来源但封面在外站时不会构建凭据或启动请求', () async {
    var headerRequests = 0;
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
        key: 'ehentai',
        name: 'fixture',
        imageHeadersBuilder: (_) {
          headerRequests++;
          return const {'Cookie': 'private-cookie'};
        },
      ));
    for (final url in [
      'https://evil.example/cover.jpg',
      'https://ehgt.org.evil.example/cover.jpg',
      'http://ehgt.org/cover.jpg',
      'https://user@ehgt.org/cover.jpg',
      'https://ehgt.org:8443/cover.jpg',
    ]) {
      final item = _item('88-abc', source: 'ehentai', cover: url);
      expect(await resolveAiResultCover(item), isNull);
      expect(
          await resolveAiResultCover(item,
              headersBuilder: () => const {'Cookie': 'override-secret'}),
          isNull);
      expect(item.coverUrl, url, reason: '拒绝网络请求不改写旧存档');
    }
    expect(headerRequests, 0);
    await addDownload('88-abc', 'ehentai', '88-abc');
    App.notifyLocalDataChanged();
    final local = await resolveAiResultCover(_item('88-abc',
        source: 'ehentai', cover: 'https://evil.example/cover.jpg'));
    expect((local as FileImage).file.path, covers['88-abc']!.path);
    expect(headerRequests, 0, reason: '网络准入不影响本地命中');
  });

  test('可信EH封面携带任务凭据时拒绝跨域重定向', () async {
    final requests = <RequestOptions>[];
    final dio = Dio()
      ..httpClientAdapter = _Adapter((options) async {
        requests.add(options);
        return ResponseBody.fromBytes([], 302,
            headers: {
              'location': ['https://evil.example/collect'],
            });
      });
    final savedImages = workCoverImageManagerForTesting;
    workCoverImageManagerForTesting = OnlineImageManager.forTesting(dio);
    addTearDown(() {
      workCoverImageManagerForTesting = savedImages;
      dio.close(force: true);
    });
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
        key: 'ehentai',
        name: 'fixture',
        imageHeadersBuilder: (_) => const {'Cookie': 'source-cookie'},
      ));
    const url = 'https://ehgt.org/redirect-ai-result.jpg';
    final provider = await resolveAiResultCover(
            _item('99-abc', source: 'ehentai', cover: url),
            headersBuilder: () => const {'Cookie': 'task-cookie'})
        as StreamImageProvider;
    await expectLater(
        Future.sync(() => provider.loadWithProgress!()),
        throwsA(isA<DioException>()
            .having((e) => e.response?.statusCode, 'status', 302)));
    expect(requests, hasLength(1));
    expect(requests.single.uri.host, 'ehgt.org');
    expect(requests.single.followRedirects, isFalse,
        reason: '实际Dio请求禁止跟随Location，外站不会收到凭据');
    expect(requests.single.headers['Cookie'], 'task-cookie');
  });

  test('停用来源不再使用存档或任务私有头进行网络读取', () async {
    final saved = appdata.settings[comicSourceSettingsIndex];
    addTearDown(() => appdata.settings[comicSourceSettingsIndex] = saved);
    appdata.settings[comicSourceSettingsIndex] = jsonEncode({
      'version': 1,
      'enabled': {'ehentai': false},
    });
    final item = _item('99-abc',
        source: 'ehentai', cover: 'https://ehgt.org/disabled.jpg');
    expect(
        await resolveAiResultCover(item,
            headersBuilder: () => const {'Cookie': 'private'}),
        isNull);
    final local =
        await resolveAiResultCover(_item('88-abc', source: 'ehentai'));
    expect((local as FileImage).file.path, covers['88-abc']!.path);
  });

  testWidgets('父级不重建时切换账号仍在重新解析时读取任务当前请求头', (tester) async {
    final requests = <RequestOptions>[];
    final imageBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
    final dio = Dio()
      ..httpClientAdapter = _Adapter((options) async {
        requests.add(options);
        return ResponseBody.fromBytes(imageBytes, 200, headers: {
          'content-type': ['image/png']
        });
      });
    final savedImages = workCoverImageManagerForTesting;
    workCoverImageManagerForTesting = OnlineImageManager.forTesting(dio);
    addTearDown(() {
      workCoverImageManagerForTesting = savedImages;
      dio.close(force: true);
    });
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(key: 'ehentai', name: 'fixture'));
    var cookie = 'task-account-one';
    var parentBuilds = 0;
    StreamImageProvider? current;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) {
        parentBuilds++;
        return AiResultCoverBuilder(
          item: _item('101-abc',
              source: 'ehentai',
              cover: 'https://ehgt.org/account-change-ai-result.png'),
          headersBuilder: () => {'Cookie': cookie},
          builder: (_, provider) {
            current = provider as StreamImageProvider?;
            return const SizedBox();
          },
        );
      }),
    ));
    Future<void> waitForProvider({String? differentFrom}) async {
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
        if (current != null && current!.key != differentFrom) return;
      }
      fail('账号变更后的封面解析没有完成');
    }

    Future<void> load(StreamImageProvider provider) async {
      final result = await provider.loadWithProgress!();
      expect(await result.stream.expand((bytes) => bytes).toList(), imageBytes);
    }

    await waitForProvider();
    final first = current!;
    await tester.runAsync(() => load(first));
    cookie = 'task-account-two';
    ComicSource.availabilityChanges.value++;
    await waitForProvider(differentFrom: first.key);
    await tester.runAsync(() => load(current!));
    expect(parentBuilds, 1, reason: '只有内部封面订阅来源代际，父级保持原来的回调');
    expect(requests.map((r) => r.headers['Cookie']),
        ['task-account-one', 'task-account-two']);
    expect(requests.every((r) => !r.followRedirects), isTrue);
    expect(current!.key, isNot(contains('task-account-two')));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  Future<void> waitForImage(WidgetTester tester) async {
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find
          .byType(RawImage)
          .evaluate()
          .any((element) => (element.widget as RawImage).image != null)) {
        return;
      }
    }
    fail('AI 清单没有显示已下载封面');
  }

  testWidgets('旧聊天横向预览缺URL仍显示真实已下载封面', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
      body: AiResultListEntryCard(
          message: AiChatMessage.resultList(items: [
        {'id': '123', 'title': '已下载旧条目', 'source': 'jm'},
      ])),
    )));
    await waitForImage(tester);
    expect(find.text('已下载旧条目'), findsOneWidget);
    expect(find.byType(AiResultCover), findsOneWidget);
    expect(find.byIcon(Icons.image_not_supported_outlined), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('停留AI清单期间下载完成会自行补封面', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
      body: AiResultCover(item: _item('778'), width: 80, height: 120),
    )));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(find.byIcon(Icons.image_not_supported_outlined), findsOneWidget);
    await tester.runAsync(() => addDownload('jm778', 'jm', '778'));
    App.notifyLocalDataChanged();
    await waitForImage(tester);
    expect(find.byIcon(Icons.image_not_supported_outlined), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
