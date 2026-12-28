/// 084 · 「已丢失的漫画」的判定谓词与页面多选回归。
///
/// ## 锁住的契约（085 A1 / A5）
///
/// 1. 判定是「递归**页图**数 == 0」，不是「文件数 == 0」：
///    - 只有 `cover.jpg` ⇒ `coverOnly`（**算丢失**，锁死下载器先写封面的坑）；
///    - 空的 `1/` 子目录 ⇒ `emptyShell`（锁死浅层 `list()` 的坑）；
///    - 任意一张纯数字图片 ⇒ `intact`，且**找到即早退**。
/// 2. 遍历抛异常 ⇒ `unknown`（页面不入列表）。
/// 3. `shouldStop` 在批与批之间生效。
/// 4. 迁移残留（`*.conflict_*` / `.*__picakeep_partial__`）与越界目录不进候选。
/// 5. 页面多选计数与已下载页同口径：长按选中 1 项、全选 3 项、标题
///    「已选择 N 个项目」。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/lost_downloads.dart';
import 'package:picakeep/pages/lost_downloads_page.dart';
import 'package:picakeep/pages/tool_display_config.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory appWorkspace;
  late List<String> savedSettings;

  setUpAll(() async {
    appWorkspace = Directory.systemTemp.createTempSync('pk084_app_');
    // 工具页跳转测试会真的推 LostDownloadsPage，并触发 `DownloadManager.init`
    // （`_getPath` 需要 App 路径 / 下载根）。只给 dataPath 还不够：缓存路径
    // 会走 path_provider，所以两个 override 都给。
    await App.init(
      dataPathOverride: p.join(appWorkspace.path, 'data'),
      cachePathOverride: p.join(appWorkspace.path, 'cache'),
    );
    savedSettings = List<String>.of(appdata.settings);
  });

  tearDownAll(() {
    DownloadManager().dispose();
    appdata.settings = savedSettings;
    try {
      appWorkspace.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('判定谓词', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('pk084_lost_');
    });

    tearDown(() {
      try {
        if (root.existsSync()) {
          root.deleteSync(recursive: true);
        }
      } catch (_) {}
    });

    Directory dir(String name) {
      final value = Directory(p.join(root.path, name))
        ..createSync(recursive: true);
      return value;
    }

    File file(String name, String fileName) {
      final value = File(p.join(root.path, name, fileName));
      value.parent.createSync(recursive: true);
      value.writeAsBytesSync(const <int>[0]);
      return value;
    }

    test('目录不存在 ⇒ directoryMissing', () {
      expect(
        classifyLostDownloadDirectoryForTesting(
          p.join(root.path, 'not-there'),
        ),
        LostDownloadKind.directoryMissing,
      );
    });

    test('zip 文件（Pixiv 打包）⇒ intact，不是 emptyShell', () async {
      // db.directory 是文件名时，`Directory` 不存在但 `File` 存在；
      // root/Shizuku 档的 `directoryExists` 对文件也返回 true，必须靠
      // `fileStat`（native `[ -f ]`）判回 intact（P1-2）。
      final zip = File(p.join(root.path, 'pixiv123.zip'))
        ..writeAsBytesSync(const <int>[0]);
      expect(zip.existsSync(), isTrue);
      expect(
        classifyLostDownloadDirectoryForTesting(zip.path),
        LostDownloadKind.intact,
      );

      // 特权通道档（root / Shizuku）同口径：这条路径不经过 dart:io 分支，
      // 必须由 `_probeWithPrivilegedAccess` 的 `fileStat` 判回 intact。
      final privileged = await scanLostDownloadCandidates(
        candidates: <LostDownloadCandidate>[
          LostDownloadCandidate(
            item: _item('pixiv123'),
            absoluteDirectory: zip.path,
            sizeMb: 1,
          ),
        ],
        usePrivilegedListing: true,
      ).toList();
      expect(
        privileged.single.kind,
        LostDownloadKind.intact,
        reason: 'zip 文件在 root/Shizuku 档也必须判 intact，不能判 emptyShell',
      );
    });

    test('空目录 ⇒ emptyShell', () {
      expect(
        classifyLostDownloadDirectoryForTesting(dir('empty').path),
        LostDownloadKind.emptyShell,
      );
    });

    test('只有空的 1/ 子目录 ⇒ emptyShell（锁死浅层判空的坑）', () {
      final value = dir('shallow');
      Directory(p.join(value.path, '1')).createSync();
      expect(
        classifyLostDownloadDirectoryForTesting(value.path),
        LostDownloadKind.emptyShell,
      );
    });

    test('只有 cover.jpg ⇒ coverOnly（算丢失）', () {
      final value = dir('cover-only');
      file('cover-only', 'cover.jpg');
      expect(
        classifyLostDownloadDirectoryForTesting(value.path),
        LostDownloadKind.coverOnly,
      );
    });

    test('封面 + 1/ 章节目录里的 1.png ⇒ intact', () {
      final value = dir('has-page');
      file('has-page', 'cover.jpg');
      file('has-page', p.join('1', '1.png'));
      expect(
        classifyLostDownloadDirectoryForTesting(value.path),
        LostDownloadKind.intact,
      );
    });

    test('非图片文件不算页图 ⇒ emptyShell', () {
      final value = dir('text-only');
      file('text-only', 'notes.txt');
      expect(
        classifyLostDownloadDirectoryForTesting(value.path),
        LostDownloadKind.emptyShell,
      );
    });

    test('遍历抛异常（Link / 权限）⇒ unknown，且不算丢失', () {
      final value = dir('broken-link');
      final kind = classifyLostDownloadDirectoryForTesting(
        value.path,
        listDirectory: (path) =>
            throw FileSystemException('link target missing', path),
      );
      expect(kind, LostDownloadKind.unknown);
      expect(
        LostDownloadEntry(
          item: _item('jm-broken'),
          absoluteDirectory: value.path,
          sizeMb: 1,
          kind: kind,
        ).isLost,
        isFalse,
      );
    });

    test('找到第一张页图就早退：不再列子目录', () {
      final value = dir('early-exit');
      final early = File(p.join(value.path, '1.png'))..writeAsBytesSync([0]);
      final sub = Directory(p.join(value.path, 'sub'))..createSync();
      final listed = <String>[];
      final kind = classifyLostDownloadDirectoryForTesting(
        value.path,
        listDirectory: (path) {
          listed.add(path);
          if (path == value.path) {
            return <FileSystemEntity>[early, sub];
          }
          return Directory(path).listSync();
        },
      );
      expect(kind, LostDownloadKind.intact);
      expect(listed, <String>[value.path],
          reason: 'root 里先遇到 1.png 就返回，sub 不应再被遍历');
    });

    test('shouldStop 在批与批之间生效：返回已判定部分', () async {
      final candidates = <LostDownloadCandidate>[
        for (var i = 0; i < 5; i++)
          LostDownloadCandidate(
            item: _item('jm$i'),
            absoluteDirectory: p.join(root.path, 'missing-$i'),
            sizeMb: 1,
          ),
      ];
      var checks = 0;
      final results = await scanLostDownloadCandidates(
        candidates: candidates,
        useIsolate: false,
        batchSize: 1,
        shouldStop: () => ++checks > 2,
      ).toList();
      expect(results.length, 2);
      expect(
          results.every(
              (entry) => entry.kind == LostDownloadKind.directoryMissing),
          isTrue);
    });

    test('迁移残留与越界目录不进候选', () async {
      final items = <DownloadedItem>[
        _item('jm1', directory: 'ok'),
        _item('jm2', directory: 'bad.conflict_1759000000000'),
        _item('jm3', directory: 'bad.__picakeep_partial__'),
        _item('jm4', directory: p.join('..', 'outside')),
      ];
      final candidates = await collectLostDownloadCandidates(
        downloadRoot: root.path,
        itemsOverride: items,
      );
      expect(candidates.map((candidate) => candidate.id), <String>['jm1']);
    });

    test('候选 → 扫描全链路（isolate 路径）：intact / coverOnly / missing', () async {
      dir('intact');
      file('intact', p.join('1', '1.png'));
      dir('cover');
      file('cover', 'cover.jpg');
      final coverItem = _item('jm2', directory: 'cover')..comicSize = 5.0;
      final items = <DownloadedItem>[
        _item('jm1', directory: 'intact'),
        coverItem,
        _item('jm3', directory: 'missing'),
      ];
      final candidates = await collectLostDownloadCandidates(
        downloadRoot: root.path,
        itemsOverride: items,
      );
      final results = await scanLostDownloadCandidates(
        candidates: candidates,
      ).toList();

      expect(
        results.map((entry) => entry.kind),
        <LostDownloadKind>[
          LostDownloadKind.intact,
          LostDownloadKind.coverOnly,
          LostDownloadKind.directoryMissing,
        ],
      );
      expect(results[1].sizeMb, 5);
      expect(results.where((entry) => entry.isLost).length, 2);
    });

    test('封面键 = current_download::原始 id::绝对目录', () {
      final directory = p.join(root.path, 'jm123');
      // `LocalCoverCache.entryKeyFor` 会把反斜杠归一成 `/`，键口径必须与
      // `local_library.dart:1181-1187` 一致。
      expect(
        lostDownloadCoverEntryKey(
          originalId: 'jm123',
          absoluteDirectory: directory,
        ),
        'current_download::jm123::${directory.replaceAll('\\', '/')}',
      );
    });
  });

  group('工具入口', () {
    test('工具定义含「已丢失的漫画」', () {
      expect(allExternalToolIds, contains(lostDownloadsToolId));
      final definition = toolDisplayDefinitionMap[lostDownloadsToolId];
      expect(definition, isNotNull);
      expect(definition!.title, '已丢失的漫画');
      expect(definition.quickLabel, '丢失漫画');
    });
  });

  group('页面', () {
    List<LostDownloadEntry> entries() => <LostDownloadEntry>[
          LostDownloadEntry(
            item: _item('jm1', title: '作品 1'),
            absoluteDirectory: '/lost/jm1',
            sizeMb: 10,
            kind: LostDownloadKind.directoryMissing,
          ),
          LostDownloadEntry(
            item: _item('jm2', title: '作品 2'),
            absoluteDirectory: '/lost/jm2',
            sizeMb: 20,
            kind: LostDownloadKind.coverOnly,
          ),
          LostDownloadEntry(
            item: _item('jm3', title: '作品 3'),
            absoluteDirectory: '/lost/jm3',
            sizeMb: 30,
            kind: LostDownloadKind.emptyShell,
          ),
        ];

    Widget app(Widget home) => MaterialApp(
          theme: ThemeData(colorSchemeSeed: Colors.purple),
          home: home,
        );

    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.pump();
    }

    testWidgets('3 条注入数据 ⇒ 3 格 + 摘要「共 3 项」', (tester) async {
      await tester.pumpWidget(
        app(LostDownloadsPage(entriesOverride: entries())),
      );
      await settle(tester);

      expect(find.byKey(const ValueKey('lost-card-jm1')), findsOneWidget);
      expect(find.byKey(const ValueKey('lost-card-jm2')), findsOneWidget);
      expect(find.byKey(const ValueKey('lost-card-jm3')), findsOneWidget);
      expect(find.textContaining('共 3 项'), findsOneWidget);
      // coverOnly 不能只有数据态：卡片上必须能看到「仅封面」角标。
      expect(
        find.byKey(const ValueKey('lost-cover-only-jm2')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('lost-cover-only-jm1')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('lost-cover-only-jm3')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    test('移除条目后 selected 同步收缩，不越界', () {
      final all = entries();
      final selected = <bool>[true, true, true];
      final removed = all[1];
      // 移除中间一条：entries / selected 必须同时裁掉同一下标。
      expect(
        removeLostDownloadEntry(
          entries: all,
          selected: selected,
          entry: removed,
        ),
        2,
      );
      expect(all.map((entry) => entry.id), <String>['jm1', 'jm3']);
      expect(selected, <bool>[true, true]);

      // 重复移除同一项：返回 null，两个列表都不动。
      expect(
        removeLostDownloadEntry(
          entries: all,
          selected: selected,
          entry: removed,
        ),
        isNull,
      );
      expect(all.length, 2);
      expect(selected, <bool>[true, true]);

      // selected 比 entries 短（旧状态 / 扫描中途）时裁 entries 也不能越界。
      final shortSelected = <bool>[true];
      expect(
        removeLostDownloadEntry(
          entries: all,
          selected: shortSelected,
          entry: all[1],
        ),
        1,
      );
      expect(all.map((entry) => entry.id), <String>['jm1']);
      expect(shortSelected, <bool>[true]);
    });

    testWidgets('长按进入多选「已选择 1 个项目」，全选后「已选择 3 个项目」', (tester) async {
      await tester.pumpWidget(
        app(LostDownloadsPage(entriesOverride: entries())),
      );
      await settle(tester);

      await tester.longPress(find.byKey(const ValueKey('lost-card-jm1')));
      await tester.pump();
      expect(find.text('已选择 1 个项目'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.more_horiz));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选择 3 个项目'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('多选态点按切换计数，归零即退出多选', (tester) async {
      await tester.pumpWidget(
        app(LostDownloadsPage(entriesOverride: entries())),
      );
      await settle(tester);

      await tester.longPress(find.byKey(const ValueKey('lost-card-jm1')));
      await tester.pump();
      expect(find.text('已选择 1 个项目'), findsOneWidget);

      // 多选态点按只切换选中，不弹「重新下载」确认框。
      await tester.tap(find.byKey(const ValueKey('lost-card-jm2')));
      await tester.pump();
      expect(find.text('已选择 2 个项目'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('lost-card-jm1')));
      await tester.pump();
      expect(find.text('已选择 1 个项目'), findsOneWidget);

      // 最后一项取消选中 ⇒ 计数归零，自动退出多选。
      await tester.tap(find.byKey(const ValueKey('lost-card-jm2')));
      await tester.pump();
      expect(find.text('已选择 0 个项目'), findsNothing);
      expect(find.text('已丢失的漫画'), findsOneWidget);
      expect(find.byIcon(Icons.close), findsNothing);
      expect(find.byIcon(Icons.more_horiz), findsNothing);
      expect(find.textContaining('下载选中'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('无数据 ⇒ 显示空态，不渲染 GridView', (tester) async {
      await tester.pumpWidget(
        app(const LostDownloadsPage(entriesOverride: <LostDownloadEntry>[])),
      );
      await settle(tester);

      expect(find.text('没有发现丢失的漫画'), findsOneWidget);
      expect(find.byType(GridView), findsNothing);
    });

    testWidgets('封面 provider 为 null ⇒ 卡片仍渲染占位，不缺格', (tester) async {
      await tester.pumpWidget(
        app(LostDownloadsPage(entriesOverride: entries())),
      );
      await settle(tester);

      expect(find.byKey(const ValueKey('lost-card-jm1')), findsOneWidget);
      expect(find.byIcon(Icons.image_not_supported), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('unknown 不进列表，只显示「1 项无法判定」', (tester) async {
      final all = <LostDownloadEntry>[
        entries().first,
        LostDownloadEntry(
          item: _item('jm-unknown'),
          absoluteDirectory: '/lost/unknown',
          sizeMb: 1,
          kind: LostDownloadKind.unknown,
          error: 'permission denied',
        ),
      ];
      await tester.pumpWidget(app(LostDownloadsPage(entriesOverride: all)));
      await settle(tester);

      expect(find.byKey(const ValueKey('lost-card-jm1')), findsOneWidget);
      expect(find.byKey(const ValueKey('lost-card-jm-unknown')), findsNothing);
      expect(find.textContaining('1 项无法判定'), findsOneWidget);
    });

    testWidgets('scanOverride 注入扫描流：进度、增量结果、结束收起进度', (tester) async {
      final controller = StreamController<LostDownloadEntry>();
      await tester.pumpWidget(
        app(LostDownloadsPage(scanOverride: () => controller.stream)),
      );
      // post-frame 启动扫描 → 订阅注入流。
      await tester.pump();
      await tester.pump();

      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('正在读取下载记录…'), findsOneWidget);

      controller.add(
        LostDownloadEntry(
          item: _item('jm1', title: '作品 1'),
          absoluteDirectory: '/lost/jm1',
          sizeMb: 10,
          kind: LostDownloadKind.directoryMissing,
        ),
      );
      controller.add(
        LostDownloadEntry(
          item: _item('jm-unknown'),
          absoluteDirectory: '/lost/unknown',
          sizeMb: 1,
          kind: LostDownloadKind.unknown,
          error: 'permission denied',
        ),
      );
      await tester.pump();
      await tester.pump();

      // 逐条 yield：丢失项立刻出现，unknown 只进计数横幅。
      expect(find.byKey(const ValueKey('lost-card-jm1')), findsOneWidget);
      expect(find.byKey(const ValueKey('lost-card-jm-unknown')), findsNothing);
      expect(find.textContaining('1 项无法判定'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);

      await controller.close();
      await tester.pump();
      await tester.pump();

      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}

CustomDownloadedItem _item(
  String id, {
  String title = '作品',
  String? directory,
}) {
  final item = CustomDownloadedItem(
    downloadedEps: const <int>[1],
    id: id,
    name: title,
    subTitle: '作者',
    tags: const <String>[],
    sourceKey: 'jm',
    sourceName: 'JM',
    cover: '',
    comicId: id,
  );
  item.directory = directory;
  return item;
}
