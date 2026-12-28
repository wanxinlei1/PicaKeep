import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/built_in/ehentai.dart' as builtin;
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/tools/get_comic_detail_tool.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';

class _Offline extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('Only neutral fixture responses are permitted');
}

class _GalleryWire implements HttpClientAdapter {
  final urls = <Uri>[];
  @override
  Future<ResponseBody> fetch(RequestOptions request, Stream<Uint8List>? body,
      Future<void>? cancel) async {
    expect(request.uri.host, 'e-hentai.org');
    urls.add(request.uri);
    return ResponseBody.fromString(
        '''<html>
      <h1 id="gn">Neutral text gallery</h1><h1 id="gj"></h1>
      <div id="gleft"><div id="gd1"><div style="background:url(https://neutral.example.org/cover.jpg)"></div></div></div>
      <div id="gdn"><a>Neutral uploader</a></div>
      <div id="rating_image" style="background-position:0px 0px"></div>
      <div id="rating_label">Average: 0</div><div class="cs">manga</div>
      <div id="gdd"><table><tr><td class="gdt2">Neutral time</td></tr><tr><td class="gdt2">18 pages</td></tr></table></div>
      <a id="favoritelink"> Add to Favorites</a></html>''',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/html']
        });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
      'EH text detail preserves pagination and warning parameters while cover requests keep strict links',
      () async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    final root = Directory.systemTemp.createTempSync('ai_eh_text_link_');
    App.dataPath = root.path;
    final settings = List<String>.of(appdata.settings);
    final sources = List<ComicSource>.of(ComicSource.sources);
    final http = HttpOverrides.current;
    final recording = LogManager.recordingEnabled;
    final wire = _GalleryWire();
    try {
      HttpOverrides.global = _Offline();
      LogManager.recordingEnabled = false;
      ComicSource.sources
        ..clear()
        ..add(builtin.ehentai);
      appdata.settings[comicSourceSettingsIndex] = '{}';
      appdata.settings[82] = '111111';
      appdata.settings[aiCapabilityGetComicDetailSettingIndex] = '1';
      EhNetwork().dioFactoryOverride =
          (options) => Dio(options)..httpClientAdapter = wire;
      const tool = GetComicDetailTool();
      for (final query in ['p=1&nw=1', 'p=0']) {
        final link = 'https://e-hentai.org/g/42/abc/?$query';
        final result = await tool.execute({'source': 'ehentai', 'id': link});
        expect(result.ok, isTrue);
        expect((result.data as Map)['title'], 'Neutral text gallery');
        expect((result.data as Map)['cover_status'], 'not_requested');
        expect(result.images, isEmpty);
        expect(wire.urls.last.toString(), link);
      }
      final cover = await tool.execute({
        'source': 'ehentai',
        'id': 'https://e-hentai.org/g/42/abc/?p=1&nw=1',
        'include_cover': true
      });
      expect(cover.ok, isFalse);
      final arbitrary = await tool.execute({
        'source': 'ehentai',
        'id': 'https://neutral.example.org/g/42/abc/?p=1'
      });
      expect(arbitrary.ok, isFalse);
      expect(wire.urls, hasLength(2));
    } finally {
      EhNetwork().dioFactoryOverride = null;
      EhNetwork().cookieJar.dispose();
      appdata.settings = settings;
      ComicSource.sources
        ..clear()
        ..addAll(sources);
      HttpOverrides.global = http;
      LogManager.recordingEnabled = recording;
      await root.delete(recursive: true);
    }
  });
}
