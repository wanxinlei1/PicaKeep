import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:picakeep/comic_source/declarative/definition.dart';

/// A real loopback site for the production JSON/HTML interpreter. It has no
/// account data, external requests, custom loaders, or fake ComicSource.
class DeclarativeUiFixture {
  late final HttpServer server;
  late final Uri origin;
  final requests = <Uri>[];
  final requestHeaders = <Map<String, String?>>[];
  bool failSecondChapter = false;
  final pageBytes = <String, Uint8List>{
    for (final chapter in ['a', 'b'])
      chapter: Uint8List.fromList(img.encodePng(
          img.Image(width: chapter == 'a' ? 8 : 10, height: 12)
            ..clear(img.ColorRgb8(
                chapter == 'a' ? 220 : 20, chapter == 'a' ? 20 : 210, 30)))),
  };
  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      requests.add(request.uri);
      requestHeaders.add({
        'cookie': request.headers.value('cookie'),
        'authorization': request.headers.value('authorization')
      });
      final html = request.headers.value('X-Format') == 'html';
      final response = request.response;
      String comic() => '<span class="id">book</span>'
          '<span class="title">Neutral workflow book</span>'
          '<img class="cover" src="https://fixture.example/cover.png">'
          '<span class="tag">neutral</span>';
      final jsonComic = {
        'id': 'book',
        'title': 'Neutral workflow book',
        'cover': 'https://fixture.example/cover.png',
        'tags': ['neutral']
      };
      if (request.uri.path == '/search' || request.uri.path == '/browse') {
        response.write(html
            ? '<article class="comic">${comic()}</article><span class="pages">1</span>'
            : jsonEncode({
                'items': [jsonComic],
                'pages': 1
              }));
      } else if (request.uri.path == '/detail/book') {
        response.write(html
            ? '${comic()}<p class="description">Neutral local fixture</p>'
                '<a class="chapter" data-id="a">Chapter A</a>'
                '<a class="chapter" data-id="b">Chapter B</a>'
            : jsonEncode({
                ...jsonComic,
                'description': 'Neutral local fixture',
                'chapters': [
                  {'id': 'a', 'title': 'Chapter A'},
                  {'id': 'b', 'title': 'Chapter B'}
                ]
              }));
      } else if (request.uri.path.startsWith('/images/')) {
        final chapter = request.uri.pathSegments.last;
        if (failSecondChapter && chapter == 'b') {
          response.statusCode = 503;
        } else {
          response.write(html
              ? '<img class="page" src="https://fixture.example/page-$chapter.png">'
              : jsonEncode({
                  'items': [
                    {'url': 'https://fixture.example/page-$chapter.png'}
                  ]
                }));
        }
      } else if (request.uri.path == '/cover.png' ||
          request.uri.path.startsWith('/page-')) {
        response.headers.contentType = ContentType('image', 'png');
        final chapter = request.uri.path.contains('page-b') ? 'b' : 'a';
        response.contentLength = pageBytes[chapter]!.length;
        response.add(pageBytes[chapter]!);
      } else {
        response.statusCode = 404;
      }
      await response.close();
    });
  }

  SourceDefinition definition({required bool html}) {
    Object field(String json, String selector,
            {String? attribute, bool all = false}) =>
        html
            ? {
                'selector': selector,
                if (attribute != null) 'attribute': attribute,
                if (all) 'all': true
              }
            : json;
    final comic = {
      'id': field('/id', '.id'),
      'title': field('/title', '.title'),
      'cover': field('/cover', '.cover', attribute: 'src'),
      'tags': field('/tags', '.tag', all: true)
    };
    Map<String, Object?> endpoint(String path, Map<String, Object> fields,
            {String? items, Map<String, String>? query}) =>
        {
          'format': html ? 'html' : 'json',
          'request': {
            'url': 'https://fixture.example/$path',
            'headers': {'X-Format': html ? 'html' : 'json'},
            if (query != null) 'query': query
          },
          'fields': fields,
          if (items != null) 'items': items
        };
    final paging = {'mode': 'page', 'totalPages': field('/pages', '.pages')};
    return SourceDefinition.parse(jsonEncode({
      'schemaVersion': 1,
      'sourceKey': html ? 'custom_ui_html' : 'custom_ui_json',
      'name': html ? 'Neutral HTML source' : 'Neutral JSON source',
      'revision': '1',
      'origins': {
        'api': ['https://fixture.example'],
        'image': ['https://fixture.example']
      },
      'search': {
        ...endpoint('search', comic,
            items: html ? '.comic' : '/items',
            query: {'q': '{keyword}', 'page': '{page}'}),
        'pagination': paging
      },
      'browse': {
        ...endpoint('browse', comic,
            items: html ? '.comic' : '/items',
            query: {'page': '{page}', 'section': '{entryId}'}),
        'entries': [
          {'id': 'latest', 'label': 'Neutral latest', 'kind': 'recommend'}
        ],
        'pagination': paging
      },
      'detail': endpoint('detail/{comicId}', {
        ...comic,
        'description': field('/description', '.description'),
        if (!html) 'chapters': '/chapters',
        if (html)
          'chapterIds': field('', '.chapter', attribute: 'data-id', all: true),
        if (html) 'chapterTitles': field('', '.chapter', all: true)
      }),
      'images': endpoint(
          'images/{chapterId}', {'url': field('/url', '', attribute: 'src')},
          items: html ? 'img.page' : '/items')
    }));
  }

  Future<void> close() => server.close(force: true);
}
