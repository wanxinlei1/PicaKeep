/// 第二十轮 · 关于页「更新下载渠道」正式 / 测试选择。
///
/// 覆盖三层：
/// 1. `foundation/update_channel.dart` 的槽位常量与归一化（空串/null/脏值回落正式）；
/// 2. 「检查更新」按渠道筛选（两档都查 releases 列表；正式档按「prerelease 标记 +
///    tag 预发布后缀」双重过滤，测试档含预发布），版本判定规则不变；
/// 3. 关于页 tile 上的选择器接线：两个选项存在、切换后写 `settings[222]`。
library;

import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/animated_segmented_control.dart';
import 'package:picakeep/foundation/app_update.dart';
import 'package:picakeep/foundation/app_update_service.dart';
import 'package:picakeep/foundation/app_update_version.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/update_channel.dart';
import 'package:picakeep/network/github_release_client.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只带检查更新用得到字段的 release 夹具。
GitHubRelease _release(
  String tag, {
  DateTime? publishedAt,
  bool prerelease = false,
}) =>
    GitHubRelease(
      tagName: tag,
      body: '',
      htmlUrl: Uri.parse(
        'https://github.com/cliallo-shiki/PicaKeep/releases/tag/$tag',
      ),
      assets: const [],
      publishedAt: publishedAt,
      prerelease: prerelease,
    );

/// 记录调用了哪个端点、以及列表请求的 `per_page`。
///
/// 直接继承真实客户端并覆盖网络方法：`AppUpdateService` 的注入点就是
/// [GitHubReleaseClient]，这样断言的正是「选了哪个端点/筛出哪一条」而不是 Dio
/// 层细节。
///
/// `fetchLatestRelease` 一律抛错：正式与测试渠道都已改为查 releases 列表，任何
/// 一档再走 `/releases/latest` 都应当让测试立即失败，而不是被静默放过。
class _FakeGitHubClient extends GitHubReleaseClient {
  _FakeGitHubClient() : super(dio: Dio());

  int latestCalls = 0;
  int listCalls = 0;
  int? lastPerPage;
  List<GitHubRelease> releases = const [];

  @override
  Future<GitHubRelease> fetchLatestRelease() async {
    latestCalls++;
    throw StateError('/releases/latest 不应再被检查更新调用');
  }

  @override
  Future<List<GitHubRelease>> fetchReleases({int perPage = 30}) async {
    listCalls++;
    lastPerPage = perPage;
    return releases;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SettingsCommitCoordinator.debugResetAllPathState();
    appdata.settings[kUpdateChannelSettingIndex] = UpdateChannel.stable.value;
  });

  tearDown(() {
    appdata.settings[kUpdateChannelSettingIndex] = UpdateChannel.stable.value;
    SettingsCommitCoordinator.debugResetAllPathState();
  });

  group('槽位常量与归一化', () {
    test('渠道落点是 222，默认值仍是空串（不改 base.dart）', () {
      expect(kUpdateChannelSettingIndex, 222);
      expect(Appdata.defaultSettingsValues[kUpdateChannelSettingIndex], '',
          reason: '预留位默认空串表示「未选择」；占用时不得改默认数组');
    });

    test('只认精确的 beta，其余一律回落正式', () {
      expect(UpdateChannel.stable.value, 'stable');
      expect(UpdateChannel.beta.value, 'beta');

      expect(parseUpdateChannel('stable'), UpdateChannel.stable);
      expect(parseUpdateChannel('beta'), UpdateChannel.beta);
      // 允许首尾空白（手工/导入路径可能带入）。
      expect(parseUpdateChannel(' beta '), UpdateChannel.beta);

      // 222 是预留位：空串 / 缺失 / null / 脏值都不能被当成 beta。
      expect(parseUpdateChannel(''), UpdateChannel.stable,
          reason: '空串是预留位的默认值，含义是「从未选择」= 正式');
      expect(parseUpdateChannel(null), UpdateChannel.stable);
      expect(parseUpdateChannel('   '), UpdateChannel.stable);
      expect(parseUpdateChannel('yes'), UpdateChannel.stable);
      expect(parseUpdateChannel('BETA'), UpdateChannel.stable);
      expect(parseUpdateChannel('beta2'), UpdateChannel.stable);
    });
  });

  group('检查更新按渠道筛选', () {
    test('正式渠道走 releases 列表并取严格正式版', () async {
      final client = _FakeGitHubClient()
        ..releases = [
          _release('v1.10.0', publishedAt: DateTime.utc(2026, 11, 25)),
        ];

      final release = await AppUpdateService(
        client: client,
        channel: UpdateChannel.stable,
      ).fetchLatest();

      expect(client.listCalls, 1);
      expect(client.latestCalls, 0, reason: '不再依赖 /releases/latest');
      expect(client.lastPerPage, 5, reason: '列表只取前 5 条，少花 API 额度');
      // `versionFromTag` 会去掉 `v` 前缀，版本字符串按 SemVer 主体保存。
      expect(release.version.version, '1.10.0');
      expect(release.sourceName, 'GitHub Releases');
    });

    test('正式渠道跳过「漏勾预发布」的 beta：v1.10.1-beta(prerelease=false) → v1.10.0',
        () async {
      final client = _FakeGitHubClient()
        ..releases = [
          // 2026-11-30 线上实况：tag 带 `-beta`，但发布时漏勾了 prerelease。
          _release('v1.10.1-beta', publishedAt: DateTime.utc(2026, 11, 30)),
          _release('v1.10.0', publishedAt: DateTime.utc(2026, 11, 25)),
        ];

      final release = await AppUpdateService(
        client: client,
        channel: UpdateChannel.stable,
      ).fetchLatest();

      expect(release.version.version, '1.10.0', reason: '正式渠道绝不能把 -beta 推给用户');
      expect(client.latestCalls, 0);
    });

    test('正式渠道跳过显式 prerelease 标记的更高版本', () async {
      final client = _FakeGitHubClient()
        ..releases = [
          _release(
            'v1.11.0',
            publishedAt: DateTime.utc(2026, 12, 1),
            prerelease: true,
          ),
          _release('v1.10.0', publishedAt: DateTime.utc(2026, 11, 25)),
        ];

      final release = await AppUpdateService(
        client: client,
        channel: UpdateChannel.stable,
      ).fetchLatest();

      expect(release.version.version, '1.10.0');
    });

    test('正式渠道列表里只有漏勾的 beta 时按检查失败，不冒充「已是最新」', () async {
      final client = _FakeGitHubClient()
        ..releases = [
          _release('v1.10.1-beta', publishedAt: DateTime.utc(2026, 11, 30)),
        ];

      await expectLater(
        AppUpdateService(client: client, channel: UpdateChannel.stable)
            .fetchLatest(),
        throwsA(
          isA<AppUpdateException>()
              .having((e) => e.message, 'message', contains('还没有可用的版本')),
        ),
      );
    });

    test('测试渠道走 releases 列表并取最新（含预发布）', () async {
      final client = _FakeGitHubClient()
        ..releases = [
          _release('v1.10.0', publishedAt: DateTime.utc(2026, 11, 20)),
          _release(
            'v1.11.0-beta.1',
            publishedAt: DateTime.utc(2026, 11, 28),
            prerelease: true,
          ),
        ];

      final release = await AppUpdateService(
        client: client,
        channel: UpdateChannel.beta,
      ).fetchLatest();

      expect(client.listCalls, 1);
      expect(client.latestCalls, 0);
      expect(client.lastPerPage, 5, reason: '列表只取前 5 条，少花 API 额度');
      expect(release.version.version, '1.11.0-beta.1',
          reason: '测试渠道必须能看到 prerelease');
      expect(
        release.releaseUrl?.pathSegments.last,
        'v1.11.0-beta.1',
        reason: '取到的必须是列表里的预发布那条',
      );
    });

    test('测试渠道按发布时间倒序挑最新，而不是接口原序', () async {
      final client = _FakeGitHubClient()
        ..releases = [
          // GitHub 列表按创建时间返回：补发的旧版本可能排在更前面，
          // 「新版本」的语义应以发布时间为准（与更新日志页同一口径）。
          _release('v1.9.9', publishedAt: DateTime.utc(2026, 10, 1)),
          _release(
            'v1.10.0-rc.1',
            publishedAt: DateTime.utc(2026, 11, 28),
            prerelease: true,
          ),
          _release('v1.10.0', publishedAt: DateTime.utc(2026, 11, 25)),
        ];

      final release = await AppUpdateService(
        client: client,
        channel: UpdateChannel.beta,
      ).fetchLatest();

      expect(release.version.version, '1.10.0-rc.1');
      expect(release.releaseUrl?.pathSegments.last, 'v1.10.0-rc.1');
    });

    test('测试渠道列表为空按检查失败处理，不冒充「已是最新」', () async {
      final client = _FakeGitHubClient()..releases = const [];

      await expectLater(
        AppUpdateService(client: client, channel: UpdateChannel.beta)
            .fetchLatest(),
        throwsA(
          isA<AppUpdateException>()
              .having((e) => e.message, 'message', contains('还没有可用的版本')),
        ),
      );
      expect(client.listCalls, 1);
    });

    test('测试渠道里最新一条 tag 无效时仍按检查失败', () async {
      final client = _FakeGitHubClient()
        ..releases = [
          _release('release-latest', publishedAt: DateTime.utc(2026, 11, 28)),
        ];

      await expectLater(
        AppUpdateService(client: client, channel: UpdateChannel.beta)
            .fetchLatest(),
        throwsA(
          isA<AppUpdateException>()
              .having((e) => e.message, 'message', contains('无法识别')),
        ),
      );
    });

    test('正式渠道远端版本更低/相等时不产生新版本判定（规则不变）', () async {
      // 版本方向由 UI 层用 compareTo 判断；这里只确认渠道分支没有改动版本
      // 解析：远端 v1.10.0 对本地 1.10.0 判等。
      final client = _FakeGitHubClient()
        ..releases = [
          _release('v1.10.0', publishedAt: DateTime.utc(2026, 11, 25)),
        ];
      final release = await AppUpdateService(
        client: client,
        channel: UpdateChannel.stable,
      ).fetchLatest();
      expect(
        release.version.compareTo(AppUpdateVersion.parse('1.10.0')),
        0,
      );
    });
  });

  group('未注入渠道时读 settings[222]', () {
    test('空串/脏值按正式，beta 按测试', () async {
      final stableClient = _FakeGitHubClient()
        ..releases = [_release('v1.10.0')];
      await AppUpdateService(client: stableClient).fetchLatest();
      expect(stableClient.listCalls, 1);
      expect(stableClient.latestCalls, 0);

      appdata.settings[kUpdateChannelSettingIndex] = 'not-a-channel';
      final dirtyClient = _FakeGitHubClient()..releases = [_release('v1.10.0')];
      await AppUpdateService(client: dirtyClient).fetchLatest();
      expect(dirtyClient.listCalls, 1, reason: '脏值必须回落正式，不能把用户带到测试渠道');
      expect(dirtyClient.latestCalls, 0);

      appdata.settings[kUpdateChannelSettingIndex] = UpdateChannel.beta.value;
      final betaClient = _FakeGitHubClient()..releases = [_release('v1.11.0')];
      await AppUpdateService(client: betaClient).fetchLatest();
      expect(betaClient.listCalls, 1);
      expect(betaClient.latestCalls, 0);
    });
  });

  group('pickLatestRelease', () {
    test('空列表返回 null', () {
      expect(pickLatestRelease(const []), isNull);
    });

    test('按发布时间倒序取最新，缺失发布时间的排最后', () {
      final older = _release('v1.0.0', publishedAt: DateTime.utc(2026, 1, 1));
      final newer = _release('v1.0.1', publishedAt: DateTime.utc(2026, 2, 1));
      final unknown = _release('v9.9.9');

      expect(pickLatestRelease([unknown, older, newer])?.tagName, 'v1.0.1');
      expect(pickLatestRelease([unknown])?.tagName, 'v9.9.9');
    });
  });

  group('hasPrereleaseSuffix', () {
    test('正式版 tag（无 - 后缀）→ false', () {
      for (final tag in [
        'v1.10.0',
        'V1.10.0',
        '1.10.0',
        ' v1.10.0 ',
        'v1.10.0+build-1', // `-` 在 `+` 构建元数据里，仍是正式版
      ]) {
        expect(hasPrereleaseSuffix(tag), isFalse, reason: tag);
      }
    });

    test('SemVer 预发布后缀（含拼写错误的 -bata）→ true', () {
      for (final tag in [
        'v1.10.1-beta', // 2026-11-30 线上实况
        'v1.10.1-bata', // 发布者拼写错误的 beta 也要识别
        'v1.0.0-rc.1',
        'v1.0.0-alpha',
        'v1.10.0-pre',
        'v1.10.0-dev',
        'v1.10.0-nightly.20261130',
        '1.2.3-beta',
      ]) {
        expect(hasPrereleaseSuffix(tag), isTrue, reason: tag);
      }
    });

    test('构建元数据与预发布后缀同时存在时仍判预发布', () {
      expect(hasPrereleaseSuffix('v1.10.0-beta+build-1'), isTrue);
    });
  });

  group('pickLatestStableRelease', () {
    test('空列表返回 null', () {
      expect(pickLatestStableRelease(const []), isNull);
    });

    test('只有漏勾预发布的 v1.10.1-beta 时返回 null（当前线上实况）', () {
      final releases = [
        _release('v1.10.1-beta', publishedAt: DateTime.utc(2026, 11, 30)),
      ];

      expect(
        pickLatestStableRelease(releases),
        isNull,
        reason: 'prerelease=false 但 tag 带 -beta，仍不能当正式版',
      );
    });

    test('[v1.10.1-beta, v1.10.0] → v1.10.0', () {
      final releases = [
        _release('v1.10.1-beta', publishedAt: DateTime.utc(2026, 11, 30)),
        _release('v1.10.0', publishedAt: DateTime.utc(2026, 11, 25)),
      ];

      expect(pickLatestStableRelease(releases)?.tagName, 'v1.10.0');
    });

    test('[v1.11.0(prerelease=true), v1.10.0] → v1.10.0', () {
      final releases = [
        _release(
          'v1.11.0',
          publishedAt: DateTime.utc(2026, 12, 1),
          prerelease: true,
        ),
        _release('v1.10.0', publishedAt: DateTime.utc(2026, 11, 25)),
      ];

      expect(pickLatestStableRelease(releases)?.tagName, 'v1.10.0');
    });

    test('多条正式版按发布时间倒序取最新，缺失发布时间的排最后', () {
      final releases = [
        _release('v1.9.0', publishedAt: DateTime.utc(2026, 10, 1)),
        _release('v1.10.0', publishedAt: DateTime.utc(2026, 11, 25)),
        _release('v9.9.9'), // 没有发布时间，不能顶掉有时间的正式版
      ];

      expect(pickLatestStableRelease(releases)?.tagName, 'v1.10.0');
    });
  });

  group('关于页「更新下载渠道」选择器', () {
    Future<PackageInfo> installed() async => PackageInfo(
          appName: 'PicaKeep',
          packageName: 'shiki.picakeep',
          version: '1.9.98',
          buildNumber: '15',
        );

    Future<void> pumpAbout(
      WidgetTester tester, {
      Size size = const Size(360, 800),
      double textScale = 1,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(
              size: size,
              textScaler: TextScaler.linear(textScale),
            ),
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: size.width,
                  child: SettingsPage(
                    initialPage: 10,
                    packageInfoLoader: installed,
                    updateLoader: () async => AppUpdateRelease(
                      version: AppUpdateVersion.parse('1.9.99'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    testWidgets('tile 上是正式/测试两档选择器且去掉了外链入口', (tester) async {
      await pumpAbout(tester);

      final tile = find.byKey(const ValueKey('about-update-channel'));
      await tester.ensureVisible(find.text('更新下载渠道'));
      await tester.pumpAndSettle();

      expect(tile, findsOneWidget);
      expect(
        find.descendant(of: tile, matching: find.text('更新下载渠道')),
        findsOneWidget,
        reason: '标题保留',
      );
      expect(
        find.descendant(of: tile, matching: find.text('GitHub Releases')),
        findsOneWidget,
        reason: '副标题保留',
      );
      expect(
        find.descendant(
          of: tile,
          matching: find.byType(AnimatedSegmentedControl<String>),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: tile, matching: find.text('正式')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: tile, matching: find.text('测试')),
        findsOneWidget,
      );
      // 去掉外链图标：宽度让给选择器，也不再有「打开 Releases 页面」的入口。
      expect(
        find.descendant(of: tile, matching: find.byIcon(Icons.open_in_new)),
        findsNothing,
      );

      final selector = tester.widget<AnimatedSegmentedControl<String>>(
        find.descendant(
          of: tile,
          matching: find.byType(AnimatedSegmentedControl<String>),
        ),
      );
      expect(selector.selected, UpdateChannel.stable.value, reason: '默认正式');
      expect(selector.height, 34);
      expect(selector.fontSize, 12);

      // 高度约束：选择器本身有 34 的高度，tile 仍不矮于 48（可点性）。
      final selectorSize = tester.getSize(
        find.descendant(
          of: tile,
          matching: find.byType(AnimatedSegmentedControl<String>),
        ),
      );
      expect(selectorSize.height, 34);
      expect(tester.getSize(tile).height, greaterThanOrEqualTo(48));
    });

    testWidgets('切换档位写 settings[222]，选中态随之更新', (tester) async {
      await pumpAbout(tester);
      await tester.ensureVisible(find.text('更新下载渠道'));
      await tester.pumpAndSettle();

      final tile = find.byKey(const ValueKey('about-update-channel'));
      final selectorFinder = find.descendant(
        of: tile,
        matching: find.byType(AnimatedSegmentedControl<String>),
      );

      await tester.tap(
        find.descendant(of: tile, matching: find.text('测试')),
      );
      await tester.pumpAndSettle();
      expect(
        appdata.settings[kUpdateChannelSettingIndex],
        UpdateChannel.beta.value,
        reason: '选「测试」后必须写 222',
      );
      expect(
        tester
            .widget<AnimatedSegmentedControl<String>>(selectorFinder)
            .selected,
        UpdateChannel.beta.value,
      );

      await tester.tap(
        find.descendant(of: tile, matching: find.text('正式')),
      );
      await tester.pumpAndSettle();
      expect(
        appdata.settings[kUpdateChannelSettingIndex],
        UpdateChannel.stable.value,
      );
      expect(
        tester
            .widget<AnimatedSegmentedControl<String>>(selectorFinder)
            .selected,
        UpdateChannel.stable.value,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('tile 本身不可点：点标题不会打开任何外部页面', (tester) async {
      final opened = <Uri>[];
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(size: Size(360, 800)),
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 360,
                  child: SettingsPage(
                    initialPage: 10,
                    packageInfoLoader: installed,
                    aboutUrlLauncher: (uri, _) async {
                      opened.add(uri);
                      return true;
                    },
                    updateLoader: () async => AppUpdateRelease(
                      version: AppUpdateVersion.parse('1.9.99'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.ensureVisible(find.text('更新下载渠道'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('更新下载渠道'));
      await tester.pumpAndSettle();
      expect(opened, isEmpty, reason: '渠道行不再有外链 onTap');
      expect(tester.takeException(), isNull);
    });

    testWidgets('窄屏 2 倍字号下渠道行不溢出', (tester) async {
      // 选择器固定 150 宽 + tile 的 title/subtitle：最挤的组合是小屏 × 大字号，
      // 这里确保它只换行/撑高，不抛 RenderFlex 溢出。
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await pumpAbout(
        tester,
        size: const Size(320, 640),
        textScale: 2,
      );
      await tester.ensureVisible(find.text('更新下载渠道'));
      await tester.pumpAndSettle();

      final tile = find.byKey(const ValueKey('about-update-channel'));
      expect(tile, findsOneWidget);
      expect(find.text('正式'), findsOneWidget);
      expect(find.text('测试'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('翻译表', () {
    test('「正式」「测试」在 zh_TW / en_US 都有翻译', () {
      final file = File('assets/translation.json');
      expect(file.existsSync(), isTrue, reason: '翻译表应存在于 assets 下');
      final decoded =
          jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      for (final locale in <String>['zh_TW', 'en_US']) {
        final map = decoded[locale] as Map<String, dynamic>;
        for (final key in <String>['正式', '测试']) {
          final value = map[key];
          expect(value, isA<String>(), reason: '$locale 缺少「$key」');
          expect((value as String).trim(), isNotEmpty,
              reason: '$locale 的「$key」不能为空');
        }
      }
    });
  });
}
