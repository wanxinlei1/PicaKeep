/// must-fix 2（066 复查）：设置页「下载根迁移未完成 → 继续」入口的 widget 测试。
///
/// ## 为什么这条必须存在
///
/// 066 在 `PixivDownloadDirTile` 里加了续跑入口，整条链有三件事**都不会自己
/// 报错**，错了只是静默失效：
/// 1. **显示判据**必须是 `hasPendingPixivRootMove`（只看文件存在）。若误用
///    `pendingPixivRootMove != null`（可解析值），journal 损坏时入口消失，
///    用户看不到"有未完成迁移"；
/// 2. 续跑成功后必须补写 `settings[pixivDownloadDirSettingIndex]`。迁移失败时
///    这一项**还没被写**（写 settings 在 `relocatePixivLibrary` 之后，见 F16），
///    漏补就长期显示旧根；
/// 3. 写完之后必须 `setState` 让入口**立刻消失**。`hasPendingPixivRootMove`
///    是每次 build 即时读取的，不重建就留在屏幕上，用户以为没搬完。
///
/// 这三点在真机上都表现为"看起来还能用，但状态是错的"，所以必须钉住。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late List<String> savedSettings;

  setUpAll(() async {
    if (Platform.isWindows) {
      // 续跑成功后本 Tile 会真的 `PixivLibrary(...).initialize()`（建目录 + 建库），
      // 所以要按 `pixiv_folders_page_test.dart` 的同款方式指向仓库内的 sqlite3.dll。
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
      );
    }
    savedPaths = PathProviderPlatform.instance;
    savedSettings = List<String>.from(appdata.settings);
    // `appdata.updateSettings()` 内部会写 SharedPreferences（`writeFirstUse` /
    // `persistAppdata`）。不 mock 会抛
    // `MissingPluginException(No implementation found for method getAll on
    // channel plugins.flutter.io/shared_preferences)`，表现为"settings 写成功了
    // 但后续 rescan 一步都没跑" —— 极难定位，所以必须在 setUpAll 里备好。
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workspace = await Directory.systemTemp.createTemp('pk66_tile_resume_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
  });
  tearDownAll(() async {
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    PathProviderPlatform.instance = savedPaths;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄；留在临时目录即可。
    }
  });
  setUp(() {
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    if (journal.existsSync()) journal.deleteSync();
  });
  tearDown(() {
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    if (journal.existsSync()) journal.deleteSync();
  });

  /// 预置一份 journal（模拟"上次搬迁没走完"）。
  File writeJournal({required String from, required String to, String stage = 'copy'}) {
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    journal.parent.createSync(recursive: true);
    journal.writeAsStringSync(jsonEncode(<String, dynamic>{
      'from': from,
      'to': to,
      'temporary': '$to.pixiv_pending_test',
      'stage': stage,
      'libraryId': 'lib-test',
    }));
    return journal;
  }

  /// 挂真实的 Tile（公开类，可直接构造），注入 runner 与重扫桩。
  Widget hostTile({
    Future<void> Function({
      String? from,
      String? to,
      bool resume,
      void Function(String stage)? afterStage,
    })? runner,
    Future<void> Function(BuildContext)? rescan,
    Future<void> Function()? resumeTaskBuilder,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: PixivDownloadDirTile(
            rootMoveRunner: runner,
            rescanLocalComics: rescan ?? (_) async {},
            resumeTaskBuilder: resumeTaskBuilder,
          ),
        ),
      ),
    );
  }

  testWidgets('预置 journal → 入口出现；续跑成功 → 写 settings[146] 且入口立刻消失',
      (tester) async {
    final from = p.join(workspace.path, 'old_root');
    final to = p.join(workspace.path, 'new_root');
    writeJournal(from: from, to: to);

    // 入口显示的前置：journal 存在。
    expect(hasPendingPixivRootMove, isTrue);
    expect(pendingPixivRootMove?.to, to);

    var resumeCalls = 0;
    var rescanCalls = 0;
    final oldSetting = appdata.settings[pixivDownloadDirSettingIndex];
    addTearDown(() {
      appdata.settings[pixivDownloadDirSettingIndex] = oldSetting;
    });
    appdata.settings[pixivDownloadDirSettingIndex] = from;

    await tester.pumpWidget(hostTile(
      runner: ({
        String? from,
        String? to,
        bool resume = false,
        void Function(String stage)? afterStage,
      }) async {
        resumeCalls++;
        expect(resume, isTrue, reason: '这条入口必须走 resume 路径');
        afterStage?.call('published');
        afterStage?.call('rebased');
        // 真实的 `_finishRelocation` 成功后会把 journal 删掉；这里如实模拟，
        // 否则第 ④ 步（入口消失）测不出来。
        final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
        if (journal.existsSync()) journal.deleteSync();
      },
      rescan: (_) async => rescanCalls++,
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // ① 入口可见。
    expect(find.text('下载根迁移未完成'), findsOneWidget);
    expect(find.text('继续'), findsNothing,
        reason: '066 的入口是整条 ListTile 可点，不是「继续」按钮形态');

    // ② 点入口 → 对话框 → 点「完成」。
    //
    // 整段在 `runAsync` 里驱动：续跑成功后会走真实
    // `PixivLibrary(...).initialize()`（建目录 + 开 sqlite）与
    // `appdata.updateSettings()`，都是真实 IO；fake-async 下它们不会推进，
    // `_resumePixivRootMove` 会停在第一个 await 上。
    await tester.tap(find.text('下载根迁移未完成'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(PixivRootMoveDialog), findsOneWidget);

    await tester.runAsync(() async {
      // 让对话框的 runner（注入桩）先跑完。
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pump();
    await tester.tap(find.widgetWithText(TextButton, '完成'));
    await tester.pump();
    for (var i = 0; i < 40 && rescanCalls == 0; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 50));
    }

    // ③ runner 只跑一次，且确实走 resume。
    expect(resumeCalls, 1);
    // ④ settings[146] 被补写成 pending.to 的规范化值。
    expect(
      appdata.settings[pixivDownloadDirSettingIndex],
      normalizeDownloadDestinationPath(to, appPrivateRoot: null),
      reason: '续跑成功后必须补写设置项，否则设置页仍显示旧根（F16）',
    );
    // ⑤ 重扫被触发（注入桩，避免真实全库扫描）。
    expect(rescanCalls, 1);
    // ⑥ 入口**立刻消失**（`setState` + `_detectLegacyEntries`）。
    expect(find.text('下载根迁移未完成'), findsNothing,
        reason: '不 setState 这条入口会留在屏幕上，用户以为没搬完');
    expect(hasPendingPixivRootMove, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('journal 损坏：入口仍出现（存在性判据），续跑后不写 settings 并提示核对',
      (tester) async {
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    journal.parent.createSync(recursive: true);
    journal.writeAsStringSync('{ 这不是 json');

    // 判据分叉的前置：文件在、但解析不出内容。
    expect(hasPendingPixivRootMove, isTrue,
        reason: '显示入口必须用存在性判据，宁可提示也不要漏');
    expect(pendingPixivRootMove, isNull);

    final oldSetting = appdata.settings[pixivDownloadDirSettingIndex];
    addTearDown(() {
      appdata.settings[pixivDownloadDirSettingIndex] = oldSetting;
    });
    appdata.settings[pixivDownloadDirSettingIndex] = 'keep-me';

    var resumeCalls = 0;
    var rescanCalls = 0;
    await tester.pumpWidget(hostTile(
      runner: ({
        String? from,
        String? to,
        bool resume = false,
        void Function(String stage)? afterStage,
      }) async {
        resumeCalls++;
        // 拿不到 from/to 也要照常续跑（让业务自己读 journal）。
        expect(from, isNull);
        expect(to, isNull);
        final j = File(p.join(App.dataPath, 'pixiv_root_move.json'));
        if (j.existsSync()) j.deleteSync();
      },
      rescan: (_) async => rescanCalls++,
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // journal 损坏也照样显示入口（这就是存在性判据的价值）。
    expect(find.text('下载根迁移未完成'), findsOneWidget);

    await tester.tap(find.text('下载根迁移未完成'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 标题降级，不抛空指针。
    expect(find.text('继续未完成的下载根迁移'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '完成'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(resumeCalls, 1);
    expect(appdata.settings[pixivDownloadDirSettingIndex], 'keep-me',
        reason: '拿不到 to 就不该盲写设置项');
    expect(rescanCalls, 0, reason: 'pending 为 null 时跳过重扫（无根可切）');
    expect(find.text('下载根迁移未完成'), findsNothing,
        reason: '第 ④ 步照做：入口必须刷新掉');
    expect(tester.takeException(), isNull);
  });

  // 077 复查 must-fix 3：页面 unmount 后迁移完成，`settings[146]` 仍必须写。
  testWidgets('页面 unmount 后迁移完成：settings[146] 仍被写入（不依赖 mounted）',
      (tester) async {
    final from = p.join(workspace.path, 'unmount_old');
    final to = p.join(workspace.path, 'unmount_new');
    writeJournal(from: from, to: to);
    expect(pendingPixivRootMove?.to, to);

    final oldSetting = appdata.settings[pixivDownloadDirSettingIndex];
    addTearDown(() {
      appdata.settings[pixivDownloadDirSettingIndex] = oldSetting;
    });
    appdata.settings[pixivDownloadDirSettingIndex] = from;

    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    var started = 0;
    await tester.pumpWidget(hostTile(
      rescan: (_) async {},
      resumeTaskBuilder: () {
        started++;
        return gate.future;
      },
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('下载根迁移未完成'), findsOneWidget);

    await tester.tap(find.text('下载根迁移未完成'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(PixivRootMoveDialog), findsOneWidget);

    // 先点「后台运行」关掉对话框（`showDialog` 才会返回），再让页面 unmount。
    await tester.tap(find.widgetWithText(TextButton, '后台运行'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(PixivRootMoveDialog), findsNothing);

    // 页面被 pop（Tile unmount），再让迁移完成。
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    await tester.pump();
    // 真实 `_finishRelocation` 成功后 `rebased` 会删 journal；注入的 future 不跑
    // 真实迁移，所以这里如实模拟，否则写屏障会拦住 `initialize()`。
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    if (journal.existsSync()) journal.deleteSync();
    gate.complete();
    for (var i = 0; i < 80; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
      if (appdata.settings[pixivDownloadDirSettingIndex] ==
          normalizeDownloadDestinationPath(to, appPrivateRoot: null)) {
        break;
      }
    }

    expect(started, 1);
    expect(
      appdata.settings[pixivDownloadDirSettingIndex],
      normalizeDownloadDestinationPath(to, appPrivateRoot: null),
      reason: '迁移成功后 journal 已删，设置写入不能因为页面 pop 被跳过（F16）',
    );
    expect(tester.takeException(), isNull);
  });
}
