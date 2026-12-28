import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/announcement_service.dart';
import 'package:picakeep/network/github_release_client.dart'
    show defaultGitHubUserAgent;
import 'package:shared_preferences/shared_preferences.dart';

/// 形状接近仓库根真实 `ANNOUNCEMENT.md`：标题 + 列表要点。
const _shortMarkdown = '''
# 公告

- 首次使用请先看引导
- 有问题请到 Issues 反馈
''';

/// 带段落正文的公告：展开后才有完整内容。
const _detailedMarkdown = '''
# 公告

- 1.10.0 正式版已经发布
- 更换了**新包名** `shiki.picakeep`

更多说明见[发布页](https://example.com/release)。
''';

Uri get _primary => Uri.parse(announcementPrimaryUrl);

Uri get _fallback => Uri.parse(announcementFallbackUrl);

AnnouncementService _service({
  required AnnouncementFetcher fetcher,
  Future<SharedPreferences> Function()? preferencesLoader,
  DateTime Function()? clock,
}) =>
    AnnouncementService(
      fetcher: fetcher,
      preferencesLoader: preferencesLoader ?? SharedPreferences.getInstance,
      clock: clock ?? DateTime.now,
    );

/// 记录请求过的公告源，并按 URL 决定返回内容或抛错。
class _ScriptedFetcher {
  _ScriptedFetcher({this.responses = const {}});

  /// key 为 URI 字符串；值是「返回文本」（String）、「确认不存在」（null）或
  /// 要抛出的异常。
  final Map<String, Object?> responses;
  final calls = <Uri>[];

  Future<String?> call(Uri uri) async {
    calls.add(uri);
    final response = responses[uri.toString()];
    if (response is String) return response;
    if (response is Exception) throw response;
    if (response == null) return null;
    throw StateError('unsupported scripted response');
  }
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

  final ResponseBody Function(RequestOptions options) respond;
  final calls = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls.add(options);
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

Dio _dioWith(_Adapter adapter) {
  final dio = Dio()..httpClientAdapter = adapter;
  addTearDown(() => dio.close(force: true));
  return dio;
}

ResponseBody _body(String text, int status) =>
    ResponseBody.fromString(text, status, headers: {
      'content-type': ['text/plain; charset=utf-8'],
    });

/// 先成功加载一次，让缓存里有内容。
Future<void> _seedCache({DateTime? savedAt}) async {
  final service = _service(
    fetcher: (_) async => _shortMarkdown,
    clock: savedAt == null ? null : () => savedAt,
  );
  final result = await service.loadAnnouncement();
  expect(result, isNotNull);
}

Future<Map<String, dynamic>?> _readCacheJson() async {
  final raw =
      (await SharedPreferences.getInstance()).getString(AnnouncementService.cacheKey);
  if (raw == null) return null;
  return jsonDecode(raw) as Map<String, dynamic>;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  group('Announcement.parse', () {
    test('extracts title and list points, with no extra details', () {
      final announcement = Announcement.parse(_shortMarkdown);

      expect(announcement, isNotNull);
      expect(announcement!.title, '公告');
      expect(announcement.summary, ['首次使用请先看引导', '有问题请到 Issues 反馈']);
      expect(announcement.hasDetails, isFalse);
      // 标题行不进正文（避免展开后重复显示标题）。
      expect(announcement.body, isNot(contains('# 公告')));
    });

    test('flags details when there is a paragraph beyond the list', () {
      final announcement = Announcement.parse(_detailedMarkdown);

      expect(announcement, isNotNull);
      expect(announcement!.summary, ['1.10.0 正式版已经发布', '更换了新包名 shiki.picakeep']);
      expect(announcement.hasDetails, isTrue);
      expect(announcement.body, contains('更多说明见'));
    });

    test('converges common inline markdown into plain text', () {
      final announcement = Announcement.parse('''
# **重要**公告

- 请阅读 [说明文档](https://example.com/doc) 与 `安装包`
- 求稳：`file_name` 里的下划线原样保留
''');

      expect(announcement, isNotNull);
      expect(announcement!.title, '重要公告');
      expect(announcement.summary.first, '请阅读 说明文档 与 安装包');
      expect(announcement.summary.last, contains('file_name'));
    });

    test('supports announcements without a heading line', () {
      final announcement =
          Announcement.parse('- 公告要点一\n- 公告要点二\n');

      expect(announcement, isNotNull);
      expect(announcement!.title, isEmpty); // UI 用本地化「公告」兜底
      expect(announcement.summary, ['公告要点一', '公告要点二']);
      expect(announcement.hasDetails, isFalse);
      expect(announcement.plainBody, '• 公告要点一\n• 公告要点二');
    });

    test('caps summary and flags details when bullets are too many', () {
      final many = '# 公告\n\n'
          '${[for (var index = 1; index <= 7; index++) '- 要点 $index'].join('\n')}';
      final announcement = Announcement.parse(many);

      expect(announcement, isNotNull);
      expect(announcement!.summary, hasLength(6));
      expect(announcement.hasDetails, isTrue);
    });

    test('plainBody converts block markers for the short-text fallback', () {
      final announcement = Announcement.parse('''
# 公告标题

> 引用说明

- 列表一
''');

      expect(announcement, isNotNull);
      expect(announcement!.plainBody, contains('引用说明'));
      expect(announcement.plainBody, contains('• 列表一'));
    });

    test('returns null for blank or decoration-only content', () {
      expect(Announcement.parse(''), isNull);
      expect(Announcement.parse('   \r\n\t'), isNull);
      expect(Announcement.parse('---\n***'), isNull);
    });

    test('normalizes CRLF line endings', () {
      final announcement =
          Announcement.parse('# 公告\r\n\r\n- 要点一\r\n- 要点二\r\n');

      expect(announcement, isNotNull);
      expect(announcement!.title, '公告');
      expect(announcement.summary, ['要点一', '要点二']);
    });
  });

  group('AnnouncementService 降级链', () {
    test('主源成功：使用主源、不请求备源，并写入缓存', () async {
      final fetcher = _ScriptedFetcher(
        responses: {announcementPrimaryUrl: _shortMarkdown},
      );
      final service = _service(
        fetcher: fetcher.call,
        clock: () => DateTime.utc(2026, 11, 29, 5, 6, 7),
      );

      final result = await service.loadAnnouncement();

      expect(result, isNotNull);
      expect(result!.fromCache, isFalse);
      expect(result.cachedAt, isNull);
      expect(result.announcement.title, '公告');
      expect(fetcher.calls, [_primary]);

      final cached = await _readCacheJson();
      expect(cached, isNotNull);
      expect(cached!['version'], AnnouncementService.cacheSchemaVersion);
      expect(cached['markdown'], _shortMarkdown);
      expect(cached['savedAt'], '2026-11-29T05:06:07.000Z');
    });

    test('主源网络失败时切到备源，并用备源内容写缓存', () async {
      final fetcher = _ScriptedFetcher(
        responses: {
          announcementPrimaryUrl: StateError('raw.githubusercontent 超时'),
          announcementFallbackUrl: _shortMarkdown,
        },
      );
      final service = _service(fetcher: fetcher.call);

      final result = await service.loadAnnouncement();

      expect(result, isNotNull);
      expect(result!.fromCache, isFalse);
      expect(result.announcement.summary, hasLength(2));
      expect(fetcher.calls, [_primary, _fallback]);
      expect((await _readCacheJson())!['markdown'], _shortMarkdown);
    });

    test('双源都失败但有缓存：返回缓存内容并标记 fromCache', () async {
      final savedAt = DateTime.utc(2026, 11, 29, 5, 6, 7);
      await _seedCache(savedAt: savedAt);
      final fetcher = _ScriptedFetcher(
        responses: {
          announcementPrimaryUrl: StateError('offline'),
          announcementFallbackUrl: StateError('offline'),
        },
      );
      final service = _service(fetcher: fetcher.call);

      final result = await service.loadAnnouncement();

      expect(result, isNotNull);
      expect(result!.fromCache, isTrue);
      expect(result.cachedAt, savedAt);
      expect(result.announcement.title, '公告');
      expect(fetcher.calls, [_primary, _fallback]);
    });

    test('双源都失败且无缓存：返回 null，不抛异常', () async {
      final fetcher = _ScriptedFetcher(
        responses: {
          announcementPrimaryUrl: StateError('offline'),
          announcementFallbackUrl: StateError('offline'),
        },
      );
      final service = _service(fetcher: fetcher.call);

      expect(await service.loadAnnouncement(), isNull);
    });

    test('主源 404 是权威的「公告不存在」：隐藏、清缓存、不请求备源', () async {
      await _seedCache();
      expect(await _readCacheJson(), isNotNull);

      final fetcher = _ScriptedFetcher(
        responses: {
          announcementPrimaryUrl: null,
          announcementFallbackUrl: _shortMarkdown,
        },
      );
      final service = _service(fetcher: fetcher.call);

      expect(await service.loadAnnouncement(), isNull);
      // 已下架的公告不能被 jsDelivr 的陈旧副本「复活」，所以直接隐藏。
      expect(fetcher.calls, [_primary]);
      expect(await _readCacheJson(), isNull);
    });

    test('主源暂时失败 + 备源确认不存在：仍可用缓存兜底', () async {
      await _seedCache();
      final fetcher = _ScriptedFetcher(
        responses: {
          announcementPrimaryUrl: StateError('offline'),
          announcementFallbackUrl: null,
        },
      );
      final service = _service(fetcher: fetcher.call);

      final result = await service.loadAnnouncement();

      expect(result, isNotNull);
      expect(result!.fromCache, isTrue);
      expect(fetcher.calls, [_primary, _fallback]);
    });

    test('主源内容为空 → 视为公告不存在，返回 null', () async {
      final fetcher = _ScriptedFetcher(
        responses: {announcementPrimaryUrl: '   \n\t  '},
      );
      final service = _service(fetcher: fetcher.call);

      expect(await service.loadAnnouncement(), isNull);
      expect(fetcher.calls, [_primary]);
    });

    test('缓存结构版本不符时按无缓存处理', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        AnnouncementService.cacheKey: jsonEncode(<String, dynamic>{
          'version': AnnouncementService.cacheSchemaVersion + 1,
          'savedAt': '2026-11-29T00:00:00.000Z',
          'markdown': _shortMarkdown,
        }),
      });
      final service = _service(
        fetcher: _ScriptedFetcher(
          responses: {
            announcementPrimaryUrl: StateError('offline'),
            announcementFallbackUrl: StateError('offline'),
          },
        ).call,
      );

      expect(await service.loadAnnouncement(), isNull);
    });

    test('缓存内容损坏时按无缓存处理', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        AnnouncementService.cacheKey: 'not json at all',
      });
      final service = _service(
        fetcher: _ScriptedFetcher(
          responses: {
            announcementPrimaryUrl: StateError('offline'),
            announcementFallbackUrl: StateError('offline'),
          },
        ).call,
      );

      expect(await service.loadAnnouncement(), isNull);
    });

    test('缓存读取失败（prefs 通道不可用）不抛异常，只按无缓存处理', () async {
      final service = _service(
        fetcher: _ScriptedFetcher(
          responses: {
            announcementPrimaryUrl: StateError('offline'),
            announcementFallbackUrl: StateError('offline'),
          },
        ).call,
        preferencesLoader: () async => throw StateError('no platform channel'),
      );

      expect(await service.loadAnnouncement(), isNull);
    });

    test('缓存写入失败不影响已经成功的加载', () async {
      final service = _service(
        fetcher: _ScriptedFetcher(
          responses: {announcementPrimaryUrl: _shortMarkdown},
        ).call,
        preferencesLoader: () async => throw StateError('no platform channel'),
      );

      final result = await service.loadAnnouncement();

      expect(result, isNotNull);
      expect(result!.fromCache, isFalse);
    });
  });

  group('AnnouncementService 默认 HTTP 抓取口径', () {
    test('200 文本走主源，并带 UA / no-cache / 不重试 / 跟随重定向', () async {
      final adapter = _Adapter((options) => _body(_shortMarkdown, 200));
      final service = AnnouncementService(dio: _dioWith(adapter));

      final result = await service.loadAnnouncement();

      expect(result, isNotNull);
      expect(result!.announcement.title, '公告');
      final request = adapter.calls.single;
      expect(request.uri.toString(), announcementPrimaryUrl);
      expect(request.headers['User-Agent'], defaultGitHubUserAgent);
      expect(request.headers['Cache-Control'], 'no-cache');
      expect(request.extra['noRetry'], isTrue);
      expect(request.followRedirects, isTrue);
      expect(request.responseType, ResponseType.plain);
      expect(request.receiveTimeout, const Duration(seconds: 15));
      expect(request.sendTimeout, const Duration(seconds: 10));
    });

    test('404 映射为「不存在」：返回 null 且不再请求备源', () async {
      final adapter = _Adapter((options) => _body('404: Not Found', 404));
      final service =
          AnnouncementService(dio: _dioWith(adapter));

      expect(await service.loadAnnouncement(), isNull);
      expect(adapter.calls, hasLength(1));
      expect(adapter.calls.single.uri.toString(), announcementPrimaryUrl);
    });

    test('5xx 映射为暂时失败：继续请求备源', () async {
      final adapter = _Adapter((options) {
        if (options.uri.toString() == announcementPrimaryUrl) {
          return _body('server error', 500);
        }
        return _body(_shortMarkdown, 200);
      });
      final service = AnnouncementService(dio: _dioWith(adapter));

      final result = await service.loadAnnouncement();

      expect(result, isNotNull);
      expect(adapter.calls, hasLength(2));
      expect(adapter.calls.first.uri.toString(), announcementPrimaryUrl);
      expect(adapter.calls.last.uri.toString(), announcementFallbackUrl);
    });

    test('200 但正文为空 → 视为公告不存在', () async {
      final adapter = _Adapter((options) => _body('   \n  ', 200));
      final service = AnnouncementService(dio: _dioWith(adapter));

      expect(await service.loadAnnouncement(), isNull);
      expect(adapter.calls, hasLength(1));
    });
  });
}