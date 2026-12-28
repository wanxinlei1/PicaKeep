import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:picakeep/foundation/app_update.dart';
import 'package:picakeep/foundation/app_update_service.dart';
import 'package:picakeep/foundation/app_update_version.dart';
import 'package:picakeep/network/github_release_client.dart';

const _apkName = 'PicaKeep-1.10.0-android-arm64-v8a.apk';
const _apkUrl =
    'https://github.com/cliallo-shiki/PicaKeep/releases/download/v1.10.0/$_apkName';
const _releaseHtmlUrl =
    'https://github.com/cliallo-shiki/PicaKeep/releases/tag/v1.10.0';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

  final ResponseBody Function(RequestOptions options) respond;
  final calls = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    calls.add(options);
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

Dio _dio(_Adapter adapter) {
  final dio = Dio()..httpClientAdapter = adapter;
  addTearDown(() => dio.close(force: true));
  return dio;
}

ResponseBody _json(Object data, {int status = 200}) =>
    ResponseBody.fromString(jsonEncode(data), status, headers: {
      'content-type': ['application/json']
    });

Map<String, Object?> _payload({
  String tagName = 'v1.10.0',
  Object? body = '### 更新内容\n- 修复阅读问题\n\n### 下载\n<div><table>old</table></div>',
  Object? htmlUrl = _releaseHtmlUrl,
  Object? assets = const [
    {
      'name': 'PicaKeep-1.10.0-linux-arm64.deb',
      'browser_download_url':
          'https://github.com/cliallo-shiki/PicaKeep/releases/download/v1.10.0/PicaKeep-1.10.0-linux-arm64.deb',
    },
    {'name': _apkName, 'browser_download_url': _apkUrl},
  ],
}) =>
    {
      'tag_name': tagName,
      'body': body,
      'html_url': htmlUrl,
      'assets': assets,
    };

void main() {
  group('request shape', () {
    test('sends identifying headers, keeps redirects and spends one attempt',
        () async {
      late RequestOptions seen;
      final adapter = _Adapter((options) {
        seen = options;
        return _json(_payload());
      });
      final release = await GitHubReleaseClient(
        dio: _dio(adapter),
        userAgent: 'PicaKeep/9.9.9 (Flutter; Android)',
      ).fetchLatestRelease();

      expect(release.tagName, 'v1.10.0');
      expect(seen.method, 'GET');
      expect(seen.uri.toString(), githubReleaseLatestApiUrl);
      expect(
        seen.headers['User-Agent'],
        'PicaKeep/9.9.9 (Flutter; Android)',
      );
      expect(seen.headers['Accept'], 'application/vnd.github+json');
      expect(seen.headers['X-GitHub-Api-Version'], '2022-11-28');
      expect(seen.followRedirects, isTrue);
      expect(seen.extra['noRetry'], isTrue);
      expect(seen.connectTimeout, const Duration(seconds: 10));
      expect(seen.receiveTimeout, const Duration(seconds: 15));
      expect(seen.sendTimeout, const Duration(seconds: 10));
    });

    test('falls back to the constant User-Agent when no version is available',
        () async {
      // This test must run before the mocked PackageInfo test below, because
      // package_info_plus caches the mocked value for the rest of the file.
      late RequestOptions seen;
      final adapter = _Adapter((options) {
        seen = options;
        return _json(_payload());
      });
      await GitHubReleaseClient(dio: _dio(adapter)).fetchLatestRelease();
      expect(seen.headers['User-Agent'], defaultGitHubUserAgent);
      expect(seen.headers['User-Agent'], isNotEmpty);
    });

    test('default User-Agent carries the installed app version', () async {
      PackageInfo.setMockInitialValues(
        appName: 'PicaKeep',
        packageName: 'shiki.picakeep',
        version: '1.10.0',
        buildNumber: '17',
        buildSignature: '',
      );
      late RequestOptions seen;
      final adapter = _Adapter((options) {
        seen = options;
        return _json(_payload());
      });
      await GitHubReleaseClient(dio: _dio(adapter)).fetchLatestRelease();
      expect(
        seen.headers['User-Agent'],
        matches(RegExp(r'^PicaKeep/1\.10\.0 \(Flutter; \w+\)$')),
      );
    });
  });

  group('payload parsing', () {
    test('parses tag, body, release page and the arm64-v8a APK asset',
        () async {
      final adapter = _Adapter((_) => _json(_payload()));
      final release = await GitHubReleaseClient(
        dio: _dio(adapter),
        userAgent: 'test-agent',
      ).fetchLatestRelease();

      expect(release.body, contains('修复阅读问题'));
      expect(release.htmlUrl, Uri.parse(_releaseHtmlUrl));
      expect(release.assets, hasLength(2));
      final apk = release.androidArm64Apk;
      expect(apk, isNotNull);
      expect(apk!.name, _apkName);
      expect(apk.downloadUrl, Uri.parse(_apkUrl));
    });

    test('matches arm64-v8a assets case-insensitively but never non-APKs',
        () async {
      final adapter = _Adapter((_) => _json(_payload(assets: [
            {
              'name': 'PicaKeep-1.10.0-android-ARM64-V8A.apk',
              'browser_download_url': _apkUrl,
            },
          ])));
      final release = await GitHubReleaseClient(
        dio: _dio(adapter),
        userAgent: 'test-agent',
      ).fetchLatestRelease();
      expect(release.androidArm64Apk?.name,
          'PicaKeep-1.10.0-android-ARM64-V8A.apk');

      final debOnly = _Adapter((_) => _json(_payload(assets: [
            {
              'name': 'PicaKeep-1.10.0-linux-arm64-v8a.deb',
              'browser_download_url':
                  'https://github.com/cliallo-shiki/PicaKeep/releases/download/v1.10.0/linux.deb',
            },
          ])));
      final noApk = await GitHubReleaseClient(
        dio: _dio(debOnly),
        userAgent: 'test-agent',
      ).fetchLatestRelease();
      expect(noApk.androidArm64Apk, isNull);
      expect(noApk.assets, hasLength(1));
    });

    test('tolerates missing body, missing assets and bad asset entries',
        () async {
      final adapter = _Adapter((_) => _json({
            'tag_name': 'v1.0.0',
            'body': null,
            'assets': [
              {'name': 'no-url.apk'},
              {'name': '', 'browser_download_url': _apkUrl},
              {
                'name': 'insecure.apk',
                'browser_download_url': 'http://example.com/a.apk'
              },
              'not-a-map',
              {'name': _apkName, 'browser_download_url': _apkUrl},
            ],
          }));
      final release = await GitHubReleaseClient(
        dio: _dio(adapter),
        userAgent: 'test-agent',
      ).fetchLatestRelease();
      expect(release.body, isEmpty);
      expect(release.htmlUrl, Uri.parse(githubReleasesPageUrl));
      expect(release.assets, hasLength(1));
      expect(release.androidArm64Apk?.name, _apkName);
    });
  });

  group('release body trimming', () {
    test('cuts the download heading and the HTML table after it', () {
      const body = '### 更新内容\n\n- 修复阅读问题\n\n### 下载\n'
          '<div align="center"><table><img src="https://img.shields.io/x"></table></div>';
      expect(
        trimGitHubReleaseBody(body),
        '### 更新内容\n\n- 修复阅读问题',
      );
    });

    test('handles CRLF and "download" spelled in English', () {
      const body = '正文\r\n## Download\r\n<table></table>';
      expect(trimGitHubReleaseBody(body), '正文');
    });

    test('keeps bodies without the download section unchanged', () {
      expect(trimGitHubReleaseBody('### 更新内容\n- 嗯'), '### 更新内容\n- 嗯');
      // Only a standalone heading ends the note; "### 下载说明" is body text.
      expect(
        trimGitHubReleaseBody('### 下载说明\n- 保留'),
        '### 下载说明\n- 保留',
      );
      expect(trimGitHubReleaseBody(''), '');
    });
  });

  group('failures are safe and typed', () {
    Future<GitHubReleaseException> failureFor(
        ResponseBody Function(RequestOptions) respond) async {
      final client = GitHubReleaseClient(
        dio: _dio(_Adapter(respond)),
        userAgent: 'test-agent',
      );
      try {
        await client.fetchLatestRelease();
      } on GitHubReleaseException catch (error) {
        return error;
      }
      throw StateError('expected GitHubReleaseException');
    }

    test('rate limited responses explain the hourly quota', () async {
      for (final status in [403, 429]) {
        final error = await failureFor(
            (_) => _json({'message': 'secret-body'}, status: status));
        expect(error.kind, GitHubReleaseError.rateLimited, reason: '$status');
        expect(error.message, contains('限制'));
        expect(error.message, isNot(contains('secret-body')));
      }
    });

    test('missing release is notFound and 5xx is a network failure', () async {
      final notFound =
          await failureFor((_) => _json({'message': 'nope'}, status: 404));
      expect(notFound.kind, GitHubReleaseError.notFound);
      final serverError =
          await failureFor((_) => _json({'message': 'oops'}, status: 500));
      expect(serverError.kind, GitHubReleaseError.network);
    });

    test('timeouts are explicit and retryable', () async {
      final error = await failureFor((options) => throw DioException(
            requestOptions: options,
            type: DioExceptionType.receiveTimeout,
            message: 'do not show this raw message',
          ));
      expect(error.kind, GitHubReleaseError.timeout);
      expect(error.message, contains('超时'));
      expect(error.message, isNot(contains('do not show')));
    });

    test('malformed payloads are invalidResponse, not crashes', () async {
      for (final response in [
        ResponseBody.fromString('not json secret', 200),
        _json({'tag_name': ''}),
        _json({'tag_name': 42}),
        _json({'tag_name': 'v1.0.0', 'body': 42}),
        _json([1, 2, 3]),
      ]) {
        final error = await failureFor((_) => response);
        expect(error.kind, GitHubReleaseError.invalidResponse);
        expect(error.message, isNot(contains('secret')));
      }
    });
  });

  group('service mapping', () {
    GitHubReleaseClient clientWith(Map<String, Object?> payload) =>
        GitHubReleaseClient(
          // 检查更新现在走 releases 列表接口，模拟响应也必须是 JSON 数组。
          dio: _dio(_Adapter((_) => _json([payload]))),
          userAgent: 'test-agent',
        );

    test('strips the tag prefix and maps notes plus the arm64 asset', () async {
      final release =
          await AppUpdateService(client: clientWith(_payload())).fetchLatest();
      expect(release.version.version, '1.10.0');
      expect(release.version.buildNumber, isEmpty);
      expect(release.notes, '### 更新内容\n- 修复阅读问题');
      expect(release.sourceName, 'GitHub Releases');
      expect(release.fileName, _apkName);
      expect(release.downloadUrl, Uri.parse(_apkUrl));
      expect(release.releaseUrl, Uri.parse(_releaseHtmlUrl));
    });

    test('keeps the release page but no download asset when arm64 is missing',
        () async {
      final release = await AppUpdateService(
        client: clientWith(_payload(assets: const [])),
      ).fetchLatest();
      expect(release.fileName, isNull);
      expect(release.downloadUrl, isNull);
      expect(release.releaseUrl, Uri.parse(_releaseHtmlUrl));
    });

    test('network failures surface as user-facing AppUpdateException',
        () async {
      final service = AppUpdateService(
        client: GitHubReleaseClient(
          dio: _dio(_Adapter((_) => _json({'message': 'x'}, status: 403))),
          userAgent: 'test-agent',
        ),
      );
      await expectLater(
        service.fetchLatest(),
        throwsA(isA<AppUpdateException>()
            .having((error) => error.message, 'message', contains('限制'))),
      );
    });

    test('an unrecognizable tag reports a check failure instead of a version',
        () async {
      // `latest` 不是合法 SemVer，且不含 `-`，不会被正式渠道的预发布过滤提前
      // 剔除，因此能走到 versionFromTag 的「无法识别」分支。
      final service = AppUpdateService(
        client: clientWith(_payload(tagName: 'latest')),
      );
      await expectLater(
        service.fetchLatest(),
        throwsA(isA<AppUpdateException>()
            .having((error) => error.message, 'message', contains('无法识别'))),
      );
    });

    test('tag parsing and the published-vs-installed direction', () {
      expect(AppUpdateService.versionFromTag('v1.10.0').version, '1.10.0');
      expect(AppUpdateService.versionFromTag('V1.10.0').version, '1.10.0');
      expect(AppUpdateService.versionFromTag('1.10.0').version, '1.10.0');
      expect(
        AppUpdateService.versionFromTag('v1.10.0-rc.1').compareTo(
          AppUpdateVersion.parse('1.10.0'),
        ),
        lessThan(0),
      );
      for (final tag in ['v', 'v1.10', 'v01.10.0', 'latest']) {
        expect(
          () => AppUpdateService.versionFromTag(tag),
          throwsA(isA<AppUpdateException>()),
          reason: tag,
        );
      }

      // The published v1.10.0 tag carries no Android versionCode, so it ties
      // with the locally installed 1.10.0+17 and is treated as up to date.
      expect(
        AppUpdateService.versionFromTag('v1.10.0')
            .compareTo(AppUpdateVersion.parse('1.10.0', buildNumber: '17')),
        0,
      );
      // The stale v1.9.24 release must never look like an upgrade.
      expect(
        AppUpdateService.versionFromTag('v1.9.24')
            .compareTo(AppUpdateVersion.parse('1.10.0', buildNumber: '17')),
        lessThan(0),
      );
    });
  });

  test('live latest release parses against the real GitHub API', () async {
    // Opt-in only: never part of the default offline regression.
    final dio = Dio();
    addTearDown(() => dio.close(force: true));
    final release = await GitHubReleaseClient(dio: dio).fetchLatestRelease();
    expect(release.tagName, matches(RegExp(r'^[vV]?\d+\.\d+\.\d+')));
    expect(release.htmlUrl.scheme, 'https');
    expect(trimGitHubReleaseBody(release.body), isNot(contains('### 下载')));
    print('Verified GitHub latest release: ${release.tagName}; '
        'arm64=${release.androidArm64Apk?.name}');
  }, skip: !const bool.fromEnvironment('PICAKEEP_VERIFY_LIVE_UPDATE'));
}
