import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:picakeep/foundation/announcement_service.dart';
import 'package:picakeep/foundation/app_update.dart';
import 'package:picakeep/foundation/app_update_version.dart';
import 'package:picakeep/pages/settings/about_update_section.dart';
import 'package:picakeep/pages/settings/app_update_download_dialog.dart';
import 'package:url_launcher/url_launcher.dart';

Future<PackageInfo> _installed({
  String version = '1.9.98',
  String buildNumber = '15',
}) async =>
    PackageInfo(
      appName: 'PicaKeep',
      packageName: 'shiki.picakeep',
      version: version,
      buildNumber: buildNumber,
    );

const _notes = '修复阅读问题\n优化本地收藏';

AppUpdateRelease _release(
  String version, {
  String build = '16',
  String notes = _notes,
  String? fileName,
  Uri? releaseUrl,
}) {
  return AppUpdateRelease(
    version: AppUpdateVersion.parse(version, buildNumber: build),
    notes: notes,
    fileName: fileName,
    downloadUrl: fileName == null
        ? null
        : Uri.parse(
            'https://github.com/cliallo-shiki/PicaKeep/releases/download/v1.9.100/$fileName',
          ),
    releaseUrl: releaseUrl,
  );
}

final _releasePage = Uri.parse(
    'https://github.com/cliallo-shiki/PicaKeep/releases/tag/v1.9.100');

/// 默认不显示公告：多数用例只关心更新区块，公告在独立用例里注入。
Future<AnnouncementLoadResult?> _noAnnouncement() async => null;

Widget _page({
  required AppUpdateLoader loader,
  Future<PackageInfo>? packageInfo,
  Future<bool> Function(Uri, LaunchMode)? launcher,
  AnnouncementLoader? announcementLoader,
  bool? isAndroidPlatform,
  UpdateDownloadTransport? downloadTransport,
  double textScale = 1,
  Brightness brightness = Brightness.light,
  bool disableAnimations = true,
}) =>
    MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.blue, brightness: brightness),
      // Wrap the Navigator as well: a home-only MediaQuery would not apply
      // large text or reduced motion to dialogs pushed onto the root overlay.
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: disableAnimations,
        ),
        child: child!,
      ),
      home: Scaffold(
        body: SingleChildScrollView(
          child: AboutUpdateSection(
            packageInfo: packageInfo ?? _installed(),
            loadLatest: loader,
            urlLauncher: launcher,
            announcementLoader: announcementLoader ?? _noAnnouncement,
            isAndroidPlatform: isAndroidPlatform,
            downloadTransport: downloadTransport,
          ),
        ),
      ),
    );

void main() {
  testWidgets('manual check is deduplicated and shows version, notes and entry',
      (tester) async {
    final pending = Completer<AppUpdateRelease>();
    var count = 0;
    await tester.pumpWidget(_page(loader: () {
      count++;
      return pending.future;
    }));
    await tester.pump();
    expect(count, 0); // Never contact a remote server just by opening About.
    expect(find.text('从 GitHub Releases 获取最新版本'), findsOneWidget);
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    expect(find.text('正在检查更新'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.tap(find.text('正在检查更新'));
    await tester.pump();
    expect(count, 1);
    pending.complete(_release('1.9.100', releaseUrl: _releasePage));
    await tester.pumpAndSettle();
    expect(find.text('发现新版本'), findsOneWidget);
    expect(find.text('V1.9.100 (16)'), findsOneWidget);
    expect(find.text('版本来源：GitHub Releases'), findsOneWidget);
    expect(find.text(_notes), findsOneWidget);
    expect(find.text('打开 Release 页面'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('检查更新'), findsOneWidget);
    expect(find.text('发现新版本 V1.9.100'), findsOneWidget);
  });

  testWidgets('animated check stops its spinner before the new version dialog',
      (tester) async {
    final pending = Completer<AppUpdateRelease>();
    await tester.pumpWidget(_page(
      loader: () => pending.future,
      disableAnimations: false,
    ));
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    final progress = tester.widget<CircularProgressIndicator>(
      find.byType(CircularProgressIndicator),
    );
    expect(
        progress.value, isNull); // Exercise the real indeterminate animation.
    pending.complete(_release('1.9.100', releaseUrl: _releasePage));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
    expect(find.text('发现新版本'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.byType(CircularProgressIndicator, skipOffstage: false),
        findsNothing);
    expect(find.text('发现新版本 V1.9.100'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'touching the download channel row during a check does not stack dialogs',
      (tester) async {
    final pending = Completer<AppUpdateRelease>();
    final opened = <Uri>[];
    await tester.pumpWidget(_page(
      loader: () => pending.future,
      launcher: (uri, _) async {
        opened.add(uri);
        return true;
      },
      disableAnimations: false,
    ));
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    // 渠道行只剩选择器可点，tile 本身没有 onTap；检查期间碰它既不打开弹窗
    // 也不打开浏览器，检查仍在继续（防止「两处动作叠加」的回归）。
    await tester.tap(find.text('更新下载渠道'));
    // Do not settle yet: checking is intentionally still animating underneath.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(AlertDialog, skipOffstage: false), findsNothing);
    expect(opened, isEmpty);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    pending.complete(_release('1.9.100', releaseUrl: _releasePage));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
    expect(find.byType(AlertDialog, skipOffstage: false), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('发现新版本'),
      ),
      findsOneWidget,
    );
    expect(find.byType(CircularProgressIndicator, skipOffstage: false),
        findsNothing);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog, skipOffstage: false), findsNothing);
    expect(find.text('发现新版本 V1.9.100'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('never claims a downgrade or an "above share" state',
      (tester) async {
    var latest = _release('1.9.98', build: '15');
    await tester.pumpWidget(_page(loader: () async => latest));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('当前已是最新版本'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    // GitHub Releases is the only source; none of the old share wording may
    // survive. A published release that is older than the installed build is
    // the normal state before a new Release is uploaded, not an error.
    latest = _release('1.9.97', build: '100');
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('当前已是最新版本'), findsOneWidget);
    expect(find.textContaining('高于'), findsNothing);
    expect(find.textContaining('分享'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('local 1.10.0 is up to date against the stale v1.9.24 release',
      (tester) async {
    await tester.pumpWidget(_page(
      packageInfo: _installed(version: '1.10.0', buildNumber: '17'),
      loader: () async => _release('v1.9.24', build: ''),
    ));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('当前已是最新版本'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a tag-style release without build number still means latest',
      (tester) async {
    await tester
        .pumpWidget(_page(loader: () async => _release('v1.9.98', build: '')));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('当前已是最新版本'), findsOneWidget);
    expect(find.textContaining('构建号'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
  });

  for (final prefix in ['v', 'V']) {
    testWidgets('version display includes only one prefix for $prefix',
        (tester) async {
      await tester.pumpWidget(_page(
        loader: () async => _release('${prefix}1.9.100'),
      ));
      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();
      expect(find.text('发现新版本 V1.9.100'), findsOneWidget);
      expect(find.text('V1.9.100 (16)'), findsOneWidget);
      expect(find.textContaining('Vv'), findsNothing);
      expect(find.textContaining('VV'), findsNothing);
    });
  }

  testWidgets('same SemVer with a newer build prompts an upgrade',
      (tester) async {
    await tester
        .pumpWidget(_page(loader: () async => _release('1.9.98', build: '16')));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('发现新版本'), findsOneWidget);
    expect(find.text('V1.9.98 (16)'), findsOneWidget);
    expect(find.text('该版本暂未提供更新说明。'), findsNothing);
  });

  testWidgets('missing notes show the explicit placeholder', (tester) async {
    await tester
        .pumpWidget(_page(loader: () async => _release('1.9.100', notes: '')));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('该版本暂未提供更新说明。'), findsOneWidget);
  });

  testWidgets('release notes render as markdown instead of raw text',
      (tester) async {
    const markdown = '## PicaKeep v1.10.1-beta\n\n### 更新内容\n\n- 修复阅读问题\n- 优化下载';
    await tester.pumpWidget(
      _page(loader: () async => _release('1.9.100', notes: markdown)),
    );
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();

    expect(find.byType(MarkdownBody), findsOneWidget);
    // 标题与列表都被解析掉了记号，用户看到的是正文而不是 `##`/`-`。
    expect(find.text('修复阅读问题'), findsOneWidget);
    expect(find.text('优化下载'), findsOneWidget);
    expect(find.text(markdown), findsNothing);
    expect(find.text('### 更新内容'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'raw network failures are hidden and the channel selector stays available',
      (tester) async {
    final opened = <Uri>[];
    await tester.pumpWidget(_page(
      loader: () async {
        throw StateError('private token=secret and raw HTTP response');
      },
      launcher: (uri, _) async {
        opened.add(uri);
        return true;
      },
    ));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('检查更新失败，请检查网络后重试'), findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
    expect(find.textContaining('StateError'), findsNothing);
    expect(find.text('当前已是最新版本'), findsNothing);
    // 失败后渠道选择器仍在（供用户改渠道重试）；它本身不打开浏览器。
    final channelTile = find.byKey(const ValueKey('about-update-channel'));
    expect(channelTile, findsOneWidget);
    expect(find.text('正式'), findsOneWidget);
    expect(find.text('测试'), findsOneWidget);
    expect(opened, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('network timeout enables retry and ignores its late response',
      (tester) async {
    final pending = Completer<AppUpdateRelease>();
    var count = 0;
    await tester.pumpWidget(_page(loader: () {
      count++;
      return count == 1 ? pending.future : Future.value(_release('1.9.100'));
    }));
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    final progress = tester.widget<CircularProgressIndicator>(
      find.byType(CircularProgressIndicator),
    );
    expect(progress.value, isNotNull); // Reduced motion uses static progress.
    await tester.pump(const Duration(seconds: 31));
    await tester.pumpAndSettle();
    expect(find.text('检查更新超时，请检查网络后重试'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('检查更新'), findsOneWidget);
    pending.complete(_release('1.9.100'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(count, 2);
    expect(find.text('发现新版本'), findsOneWidget);
  });

  testWidgets(
      'package info timeout stops loading without contacting the source',
      (tester) async {
    final pending = Completer<PackageInfo>();
    var count = 0;
    await tester.pumpWidget(_page(
      packageInfo: pending.future,
      loader: () async {
        count++;
        return _release('1.9.100');
      },
    ));
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 11));
    await tester.pumpAndSettle();
    expect(find.text('无法读取当前版本，请重新打开关于页面后重试'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('检查更新'), findsOneWidget);
    expect(count, 0);
    pending.complete(await _installed());
    await tester.pumpAndSettle();
    expect(count, 0);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets(
      'a user-facing failure is not reported as latest and allows retry',
      (tester) async {
    var count = 0;
    await tester.pumpWidget(_page(loader: () async {
      if (++count == 1) {
        throw const AppUpdateException('GitHub 暂时限制了更新检查，请稍后再试');
      }
      return _release('1.9.100');
    }));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('GitHub 暂时限制了更新检查，请稍后再试'), findsOneWidget);
    expect(find.text('当前已是最新版本'), findsNothing);
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(count, 2);
    expect(find.text('发现新版本'), findsOneWidget);
  });

  testWidgets('unknown installed version does not contact the source',
      (tester) async {
    var count = 0;
    final packageInfo = Completer<PackageInfo>();
    await tester.pumpWidget(_page(
      packageInfo: packageInfo.future,
      loader: () async {
        count++;
        return _release('1.9.100');
      },
    ));
    await tester.tap(find.text('检查更新'));
    packageInfo.completeError(StateError('private platform failure'));
    await tester.pumpAndSettle();
    expect(count, 0);
    expect(find.text('无法读取当前版本，请重新打开关于页面后重试'), findsOneWidget);
    expect(find.textContaining('private platform failure'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('late response after disposal does not open a dialog',
      (tester) async {
    final pending = Completer<AppUpdateRelease>();
    await tester.pumpWidget(_page(loader: () => pending.future));
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    pending.complete(_release('1.9.100'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'release page button opens the exact release URL and can be hidden',
      (tester) async {
    final opened = <Uri>[];
    final modes = <LaunchMode>[];
    Future<bool> launcher(Uri uri, LaunchMode mode) async {
      opened.add(uri);
      modes.add(mode);
      return true;
    }

    await tester.pumpWidget(_page(
      loader: () async => _release('1.9.100', releaseUrl: _releasePage),
      launcher: launcher,
    ));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开 Release 页面'));
    await tester.pumpAndSettle();
    expect(opened, [_releasePage]);
    expect(modes, [LaunchMode.externalApplication]);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // A release payload without html_url must not show a dead action.
    await tester.pumpWidget(_page(loader: () async => _release('1.9.100')));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('打开 Release 页面'), findsNothing);
    expect(find.text('关闭'), findsOneWidget);
  });

  // 旧「失败浏览器启动」用例随外链入口一起删除：渠道行现在只有选择器，
  // 不再有可失败的浏览器动作。选择器接线由 test/update_channel_test.dart 覆盖。

  group('公告区', () {
    testWidgets('shows the title and points without a toggle for short notices',
        (tester) async {
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.98', build: '15'),
        announcementLoader: () async => const AnnouncementLoadResult(
          announcement: Announcement(
            title: '版本公告',
            summary: ['要点一', '要点二'],
            body: '',
            hasDetails: false,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('about-announcement')), findsOneWidget);
      expect(find.text('版本公告'), findsOneWidget);
      expect(find.text('要点一'), findsOneWidget);
      expect(find.text('要点二'), findsOneWidget);
      expect(
          find.byKey(const ValueKey('about-announcement-toggle')), findsNothing);
      // 公告不抢「检查更新」的位置，入口仍可用。
      expect(find.text('检查更新'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('falls back to the localized title when the notice has none',
        (tester) async {
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.98', build: '15'),
        announcementLoader: () async => const AnnouncementLoadResult(
          announcement: Announcement(
            title: '',
            summary: ['要点一'],
            body: '',
            hasDetails: false,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('公告'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('hides the whole block when loading fails or returns null',
        (tester) async {
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.98', build: '15'),
        announcementLoader: () async => throw StateError('offline secret token'),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('about-announcement')), findsNothing);
      expect(find.textContaining('offline secret'), findsNothing);
      expect(find.text('检查更新'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 换一棵全新的 widget 树，让 initState 重新走一次 loader。
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.98', build: '15'),
        announcementLoader: () async => null,
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('about-announcement')), findsNothing);
      expect(find.text('检查更新'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('expands short detail text as plain Text and collapses again',
        (tester) async {
      const details = '第一段说明。\n\n第二段说明。';
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.98', build: '15'),
        announcementLoader: () async => const AnnouncementLoadResult(
          announcement: Announcement(
            title: '公告',
            summary: ['概要'],
            body: details,
            hasDetails: true,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final toggle = find.byKey(const ValueKey('about-announcement-toggle'));
      expect(find.text('查看全文'), findsOneWidget);
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();

      expect(find.text('收起'), findsOneWidget);
      expect(find.text(details), findsOneWidget);

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.text(details), findsNothing);
      expect(find.text('查看全文'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders long detail text with MarkdownBody', (tester) async {
      final details = '第一段。\n\n${'很长的说明内容。' * 60}';
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.98', build: '15'),
        announcementLoader: () async => AnnouncementLoadResult(
          announcement: Announcement(
            title: '公告',
            summary: const ['概要'],
            body: details,
            hasDetails: true,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final toggle = find.byKey(const ValueKey('about-announcement-toggle'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();

      expect(find.byType(MarkdownBody), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('survives 2x text on a narrow screen', (tester) async {
      await tester.binding.setSurfaceSize(const Size(375, 812));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.98', build: '15'),
        announcementLoader: () async => const AnnouncementLoadResult(
          announcement: Announcement(
            title: '版本公告标题可能会比较长一些',
            summary: ['第一条要点内容也可能会比较长，需要换行显示', '第二条要点'],
            body: '',
            hasDetails: false,
          ),
        ),
        textScale: 2,
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('about-announcement')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('直接下载', () {
    testWidgets(
        'Android + arm64 asset feeds url/fileName/headers into the download bridge',
        (tester) async {
      final methods = <String>[];
      final payloads = <Map<String, Object?>?>[];
      Future<Map<Object?, Object?>?> transport(
        String method,
        Map<String, Object?>? arguments,
      ) async {
        methods.add(method);
        payloads.add(arguments);
        if (method == 'status') return null;
        if (method == 'start') {
          return <Object?, Object?>{
            'state': 'finished',
            'fileName': arguments?['fileName'],
            'path': '/storage/emulated/0/Download/${arguments?['fileName']}',
            'received': 1024,
            'total': 1024,
          };
        }
        return null;
      }

      const fileName = 'PicaKeep-1.9.100-android-arm64-v8a.apk';
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.100',
            fileName: fileName, releaseUrl: _releasePage),
        isAndroidPlatform: true,
        downloadTransport: transport,
      ));
      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();

      expect(find.text('直接下载'), findsOneWidget);
      await tester.tap(find.text('直接下载'));
      await tester.pumpAndSettle();

      // 新版本弹窗先关闭，再出现下载弹窗（不叠两层 AlertDialog）。
      expect(find.text('发现新版本'), findsNothing);
      expect(find.byType(AppUpdateDownloadDialog), findsOneWidget);
      expect(methods.first, 'status');
      final startIndex = methods.indexOf('start');
      expect(startIndex, greaterThan(0));
      final request = payloads[startIndex]!;
      expect(
        request['url'],
        'https://github.com/cliallo-shiki/PicaKeep/releases/download/'
        'v1.9.100/$fileName',
      );
      expect(request['fileName'], fileName);
      expect(request['headers'], isEmpty);
      expect(find.text('下载完成'), findsOneWidget);
      expect(find.text('安装'), findsOneWidget);

      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('non-Android keeps the browser release-page fallback',
        (tester) async {
      final opened = <Uri>[];
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.100',
            fileName: 'PicaKeep-1.9.100-android-arm64-v8a.apk',
            releaseUrl: _releasePage),
        isAndroidPlatform: false,
        launcher: (uri, _) async {
          opened.add(uri);
          return true;
        },
      ));
      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();

      expect(find.text('直接下载'), findsNothing);
      expect(find.text('打开 Release 页面'), findsOneWidget);
      await tester.tap(find.text('打开 Release 页面'));
      await tester.pumpAndSettle();
      expect(opened, [_releasePage]);

      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('Android without an arm64 asset also falls back to the browser',
        (tester) async {
      final opened = <Uri>[];
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.100', releaseUrl: _releasePage),
        isAndroidPlatform: true,
        launcher: (uri, _) async {
          opened.add(uri);
          return true;
        },
      ));
      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();

      expect(find.text('直接下载'), findsNothing);
      await tester.tap(find.text('打开 Release 页面'));
      await tester.pumpAndSettle();
      expect(opened, [_releasePage]);

      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('direct download stays usable at 2x text on a narrow screen',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(375, 812));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_page(
        loader: () async => _release('1.9.100',
            fileName: 'PicaKeep-1.9.100-android-arm64-v8a.apk',
            releaseUrl: _releasePage),
        isAndroidPlatform: true,
        textScale: 2,
        downloadTransport: (method, arguments) async =>
            method == 'status' ? null : <Object?, Object?>{'state': 'failed'},
      ));
      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();

      expect(find.text('直接下载'), findsOneWidget);
      final buttons =
          find.byWidgetPredicate((widget) => widget is ButtonStyleButton);
      for (final element in buttons.evaluate()) {
        final buttonSize = tester.getSize(find.byWidget(element.widget));
        expect(buttonSize.height, greaterThanOrEqualTo(48));
        expect(buttonSize.width, greaterThanOrEqualTo(48));
      }
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(find.text('直接下载'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('直接下载'));
      await tester.pumpAndSettle();

      expect(find.byType(AppUpdateDownloadDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('关闭'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  for (final brightness in Brightness.values) {
    for (final size in [const Size(375, 812), const Size(812, 375)]) {
      testWidgets(
          'new version dialog scrolls at 2x text in $brightness at $size',
          (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(_page(
          loader: () async => _release('1.9.100',
              fileName: 'PicaKeep-1.9.100-android-arm64-v8a.apk',
              releaseUrl: _releasePage),
          textScale: 2,
          brightness: brightness,
        ));
        for (final element in find.byType(ListTile).evaluate()) {
          expect(tester.getSize(find.byWidget(element.widget)).height,
              greaterThanOrEqualTo(48));
        }
        await tester.tap(find.text('检查更新'));
        await tester.pumpAndSettle();
        final dialogContext = tester.element(find.byType(AlertDialog));
        expect(MediaQuery.textScalerOf(dialogContext).scale(10), 20);
        expect(MediaQuery.disableAnimationsOf(dialogContext), isTrue);
        expect(Theme.of(dialogContext).brightness, brightness);
        final buttons =
            find.byWidgetPredicate((widget) => widget is ButtonStyleButton);
        expect(buttons, findsNWidgets(2));
        for (final element in buttons.evaluate()) {
          final buttonSize = tester.getSize(find.byWidget(element.widget));
          expect(buttonSize.height, greaterThanOrEqualTo(48));
          expect(buttonSize.width, greaterThanOrEqualTo(48));
        }
        await tester.ensureVisible(find.text('关闭'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);
      });
    }
  }
}
