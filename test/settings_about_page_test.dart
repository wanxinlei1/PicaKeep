import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:picakeep/foundation/changelog_service.dart';
import 'package:picakeep/pages/settings/changelog_page.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:picakeep/foundation/app_update.dart';
import 'package:picakeep/foundation/app_update_version.dart';
import 'package:url_launcher/url_launcher.dart';

import 'support/release_identity.dart';

PackageInfo _packageInfo({
  String version = '1.9.54',
  String buildNumber = '1',
}) {
  return PackageInfo(
    appName: 'PicaKeep',
    packageName: kAndroidPackageName,
    version: version,
    buildNumber: buildNumber,
  );
}

Widget _aboutPage({
  required PackageInfoLoader packageInfoLoader,
  AboutUrlLauncher? aboutUrlLauncher,
  AppUpdateLoader? updateLoader,
  ChangelogLoader? changelogLoader,
  Key? settingsPageKey,
  double textScale = 1,
}) {
  return MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(360, 800),
        textScaler: TextScaler.linear(textScale),
      ),
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 360,
            child: SettingsPage(
              key: settingsPageKey,
              initialPage: 10,
              packageInfoLoader: packageInfoLoader,
              aboutUrlLauncher: aboutUrlLauncher,
              updateLoader: updateLoader,
              changelogLoader: changelogLoader,
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('formatAboutVersionText', () {
    test('uses the installed version and non-zero build number', () {
      expect(
        formatAboutVersionText(version: '1.9.54', buildNumber: '1'),
        'V1.9.54 (1)',
      );
    });

    test('omits blank and zero build numbers without a hard-coded fallback',
        () {
      expect(
        formatAboutVersionText(version: '1.9.54', buildNumber: ''),
        'V1.9.54',
      );
      expect(
        formatAboutVersionText(version: '1.9.54', buildNumber: '0'),
        'V1.9.54',
      );
      expect(
        formatAboutVersionText(version: ' ', buildNumber: '1'),
        '版本未知',
      );
    });
  });

  testWidgets('shows mocked package details, copy, and both external entries',
      (tester) async {
    final openedUrls = <Uri>[];
    final launchModes = <LaunchMode>[];
    await tester.pumpWidget(
      _aboutPage(
        packageInfoLoader: () async => _packageInfo(),
        aboutUrlLauncher: (uri, mode) async {
          openedUrls.add(uri);
          launchModes.add(mode);
          return true;
        },
      ),
    );
    await tester.pump();

    expect(find.text('PicaKeep'), findsOneWidget);
    expect(find.text('V1.9.54 (1)'), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    final appIcon = tester.widget<Image>(find.byType(Image));
    expect(appIcon.image, isA<AssetImage>());
    expect((appIcon.image as AssetImage).assetName, 'assets/app_icon.png');
    expect(
      find.text(
        '把喜欢的漫画好好留在身边。\n专注本地收藏、整理与阅读，也支持多源下载和局域网跨设备浏览。',
      ),
      findsOneWidget,
    );
    expect(find.text('项目地址'), findsOneWidget);
    expect(find.text('问题反馈 (GitHub)'), findsOneWidget);

    await tester.ensureVisible(find.text('项目地址'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('项目地址'));
    await tester.pump();
    await tester.ensureVisible(find.text('问题反馈 (GitHub)'));
    await tester.tap(find.text('问题反馈 (GitHub)'));
    await tester.pump();

    expect(
      openedUrls,
      orderedEquals([
        Uri.parse('https://github.com/cliallo-shiki/PicaKeep'),
        Uri.parse('https://github.com/cliallo-shiki/PicaKeep/issues'),
      ]),
    );
    expect(
      launchModes,
      orderedEquals([
        LaunchMode.externalApplication,
        LaunchMode.externalApplication,
      ]),
    );
  });

  testWidgets('About exposes a changelog entry that opens the changelog page',
      (tester) async {
    await tester.pumpWidget(_aboutPage(
      packageInfoLoader: () async => _packageInfo(),
      changelogLoader: () async => const ChangelogLoadResult(entries: [
        ChangelogEntry(version: '1.10.0', title: 'v1.10.0', body: '- ok'),
      ]),
    ));
    await tester.pumpAndSettle();

    expect(find.text('更新日志'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('about-changelog')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('about-changelog')));
    await tester.pumpAndSettle();

    expect(find.byType(ChangelogPage), findsOneWidget);
    expect(find.text('V1.10.0'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'About exposes a working check-update entry without auto requests',
      (tester) async {
    var requests = 0;
    await tester.pumpWidget(_aboutPage(
      packageInfoLoader: () async =>
          _packageInfo(version: '1.9.98', buildNumber: '15'),
      updateLoader: () async {
        requests++;
        return AppUpdateRelease(
            version: AppUpdateVersion.parse('1.9.99', buildNumber: '16'));
      },
    ));
    await tester.pumpAndSettle();
    expect(requests, 0);
    expect(find.text('检查更新'), findsOneWidget);
    expect(find.text('更新下载渠道'), findsOneWidget);
    await tester.ensureVisible(find.text('检查更新'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(requests, 1);
    expect(find.text('发现新版本'), findsOneWidget);
    expect(find.text('V1.9.99 (16)'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps the version area stable while loading and handles errors',
      (tester) async {
    final completer = Completer<PackageInfo>();
    var loadCount = 0;
    await tester.pumpWidget(
      _aboutPage(
        packageInfoLoader: () {
          loadCount += 1;
          return completer.future;
        },
      ),
    );

    final versionFinder = find.byKey(const ValueKey('about-version'));
    expect(find.text('版本读取中'), findsOneWidget);
    final loadingSize = tester.getSize(versionFinder);
    expect(loadCount, 1);

    completer.complete(_packageInfo());
    await tester.pump();

    expect(find.text('V1.9.54 (1)'), findsOneWidget);
    expect(tester.getSize(versionFinder).height, loadingSize.height);
    expect(loadCount, 1);

    await tester.pumpWidget(
      _aboutPage(
        packageInfoLoader: () =>
            Future<PackageInfo>.error(StateError('test failure')),
        aboutUrlLauncher: (_, __) async => false,
        settingsPageKey: const ValueKey('failed-about-page'),
        textScale: 1.8,
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('版本未知'), findsOneWidget);
    await tester.ensureVisible(find.text('项目地址'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('项目地址'));
    await tester.pump();
    expect(find.text('无法打开项目地址'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
