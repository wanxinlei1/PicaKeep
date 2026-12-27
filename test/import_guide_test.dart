/// 导入指引页（`ImportGuidePage`）的可见路径与执行分支测试。
///
/// 覆盖四条路径：原项目·无已下载 / 原项目·有已下载 / venera·仅数据 /
/// venera·连同目录，以及常见的降级与拦截分支。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:picakeep/foundation/user_data_transfer.dart';
import 'package:picakeep/foundation/user_data_transfer_venera.dart';
import 'package:picakeep/foundation/local_favorites_update.dart'
    show LocalFavoriteUpdateReport;
import 'package:picakeep/foundation/venera_download_list.dart';
import 'package:picakeep/foundation/venera_manual_download_list.dart';
import 'package:picakeep/foundation/venera_import_marker.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
import 'package:picakeep/foundation/venera_match_store.dart'
    show normalizeVeneraMatchRoot;
import 'package:picakeep/foundation/venera_move.dart';
import 'package:picakeep/foundation/venera_move_controller.dart';
import 'package:picakeep/pages/settings/import_guide_page.dart';
import 'package:picakeep/pages/settings/venera_post_import_page.dart'
    show VeneraPostImportFolderPicker, VeneraPostImportUpdateRunner;

const _openKey = ValueKey('guide-test-open');
const _nextKey = ValueKey('guide-next');
const _finishKey = ValueKey('guide-finish');

const _welcomeTitle = '把你在别处积累的数据搬进来';
const _kindTitle = '你要导入哪种数据？';
const _packageTitle = '选择数据包';
const _hasDownloadsTitle = '你有原来 app 或本 app 以前需要导入的已下载漫画吗？';
const _modeTitle = '要连同 venera 的下载目录一起接过来吗？';
const _sourceTitle = 'venera 的下载根在哪里？';
const _targetTitle = '本应用的下载目录设哪里？';
const _moveChoiceTitle = '下载好的作品要搬到本应用下载目录吗？';

VeneraPackage _emptyPackage() => const VeneraPackage(
      folders: <VeneraFolder>[],
      histories: <VeneraHistoryRow>[],
      imageFavorites: <VeneraImageFavoriteRow>[],
      cookieBytes: null,
      sourceData: <String, Uint8List>{},
      sourceKeys: <String>[],
      warnings: <String>[],
    );

Widget _host(ImportGuidePage page, {double textScale = 1}) {
  return MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
      ),
      child: child!,
    ),
    home: Scaffold(
      body: Center(
        child: Builder(
          builder: (context) => ElevatedButton(
            key: _openKey,
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute<void>(builder: (_) => page),
            ),
            child: const Text('打开引导'),
          ),
        ),
      ),
    ),
  );
}

Future<void> _open(
  WidgetTester tester,
  ImportGuidePage page, {
  double textScale = 1,
}) async {
  await tester.pumpWidget(_host(page, textScale: textScale));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(_openKey));
  await tester.pumpAndSettle();
}

Future<void> _advance(WidgetTester tester) async {
  if (await _closePostImportStubIfShown(tester)) return;
  final next = find.byKey(_nextKey);
  if (next.evaluate().isNotEmpty) {
    await tester.tap(next);
  } else {
    await tester.tap(find.byKey(_finishKey));
  }
  await tester.pump();
  await tester.pumpAndSettle();
  await _closePostImportStubIfShown(tester);
}

/// 124 §124.16：venera·连同目录 导入完成后先进「更新信息 + 匹配」页（这里用
/// 替身）。替身出现就点「关闭后流程（回结果页）」回到原结果页，让既有的结果页
/// 断言继续有效；想停在后流程页的用例不要用 [_advance] 收尾，直接断言 stub。
Future<bool> _closePostImportStubIfShown(WidgetTester tester) async {
  final close = find.byKey(const ValueKey('post-import-stub-close'));
  if (close.evaluate().isEmpty) return false;
  await tester.tap(close);
  await tester.pumpAndSettle();
  return true;
}

/// 导入后「更新信息 + 匹配」进度页的替身（124 §124.16）。
///
/// 本文件只验证「导入完成后进入了后流程页」；真实进度页的行为由
/// `venera_post_import_page_test.dart` 覆盖。两个出口：
/// - 「关闭并回结果页」→ pop(false)：回导入页结果页继续原断言；
/// - 「完成后关闭」→ pop(true)：验证「完成」会连导入页一起关（回宿主）。
class _PostImportStubPage extends StatelessWidget {
  const _PostImportStubPage();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          key: const ValueKey('post-import-stub'),
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Text('post-import-stub'),
            TextButton(
              key: const ValueKey('post-import-stub-close'),
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('关闭后流程（回结果页）'),
            ),
            TextButton(
              key: const ValueKey('post-import-stub-finish'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('完成后关闭（回宿主）'),
            ),
          ],
        ),
      ),
    );
  }
}

Widget _postImportStubBuilder(BuildContext context) =>
    const _PostImportStubPage();

Future<void> _tap(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// 网络暂停框弹出时，背后的执行中页面还有不确定进度条（无限动画），
/// `pumpAndSettle` 永远不会 settle；用有限次 pump 推进弹窗动画即可。
Future<void> _pumpPaused(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump();
}

/// venera · 连同目录的「是否搬到本应用下载目录」三选必选一步：既有流程用例
/// 统一选「以后再说」（= 不搬）再继续；选「搬」的自动触发由专门用例覆盖。
Future<void> _advanceMoveChoiceLater(WidgetTester tester) async {
  // 还在「本应用下载目录」步：先点「继续」进入三选步。
  await _advance(tester);
  await _tap(tester, 'import-guide-move-later');
  await _advance(tester);
}

/// 引导三选测试用：记录调用的假搬迁引擎（不触真实文件 / SQLite）。
class _RecordingMoveEngine implements VeneraMoveEngine {
  _RecordingMoveEngine({
    List<VeneraMoveEntry> entries = const <VeneraMoveEntry>[],
  }) : entries = List<VeneraMoveEntry>.of(entries);

  final List<VeneraMoveEntry> entries;
  final List<String> calls = <String>[];
  final List<String> roots = <String>[];

  @override
  String get stagingRoot => '/fake/staging';

  @override
  String get targetRoot => '/fake/target';

  @override
  int get progressIntervalMs => 10;

  @override
  Future<List<VeneraMoveEntry>> listMovableEntries() async {
    calls.add('listMovableEntries');
    return List<VeneraMoveEntry>.of(entries);
  }

  @override
  Future<VeneraMoveEntryResult> moveById(String id) async {
    calls.add('moveById:$id');
    return VeneraMoveEntryResult(
      id: id,
      name: id,
      status: VeneraMoveEntryStatus.moved,
    );
  }

  @override
  Future<VeneraMoveEntryResult> moveEntry(VeneraMoveEntry entry) =>
      moveById(entry.id);

  @override
  Future<VeneraMoveResult> moveAll({
    void Function(VeneraMoveProgress progress)? onProgress,
    bool Function()? shouldStop,
  }) async {
    calls.add('moveAll');
    final results = <VeneraMoveEntryResult>[];
    var moved = 0;
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      onProgress?.call(VeneraMoveProgress(
        totalEntries: entries.length,
        doneEntries: i,
        movedEntries: moved,
        skippedEntries: 0,
        failedEntries: 0,
        currentEntry: entry.name,
        entryIndex: i + 1,
      ));
      results.add(VeneraMoveEntryResult(
        id: entry.id,
        name: entry.name,
        status: VeneraMoveEntryStatus.moved,
      ));
      moved++;
      onProgress?.call(VeneraMoveProgress(
        totalEntries: entries.length,
        doneEntries: i + 1,
        movedEntries: moved,
        skippedEntries: 0,
        failedEntries: 0,
        currentEntry: entry.name,
        entryIndex: i + 1,
      ));
    }
    return VeneraMoveResult(
      entries: List<VeneraMoveEntryResult>.unmodifiable(results),
      totalEntries: entries.length,
    );
  }
}

VeneraMoveEntry _movableEntry(String id, String name) => VeneraMoveEntry(
      id: id,
      title: name,
      subtitle: '',
      time: 0,
      directory: name,
      size: 0,
      json: '{}',
    );

/// 真控制器 + 假引擎（不触真实文件 / SQLite；不碰 App 级通知）。
VeneraMoveController _moveControllerFor(_RecordingMoveEngine engine) {
  final controller = VeneraMoveController(
    engineFactory: (stagingRoot, targetRoot) {
      engine.roots.add('$stagingRoot -> $targetRoot');
      return engine;
    },
    stagingRootLoader: () async => '/tmp/venera-root',
    targetRootLoader: () async => '/tmp/app-root',
    onDataChanged: () {},
    progressIntervalMs: 1,
  );
  addTearDown(controller.dispose);
  return controller;
}

/// 走 venera · 连同下载目录流程到三选步骤（`moveChoice`）。
Future<void> _walkToMoveChoice(WidgetTester tester) async {
  await _advance(tester);
  await _tap(tester, 'import-guide-kind-venera');
  await _advance(tester);
  await _tap(tester, 'import-guide-pick-package');
  await _advance(tester);
  await _tap(tester, 'import-guide-venera-has-downloads-no');
  await _advance(tester);
  await _tap(tester, 'import-guide-mode-with-dir');
  await _advance(tester);
  await _tap(tester, 'import-guide-browse-source');
  await _advance(tester);
  await _tap(tester, 'import-guide-browse-target');
  await _advance(tester);
}

/// withDownloadDir 流程的引导页（所有真实 IO 走替身）。
ImportGuidePage _withDirGuide({
  VeneraMoveController? moveController,
  WidgetBuilder? moveProgressPageBuilder,
}) {
  return ImportGuidePage(
        networkReachabilityProbe: () async => true,
    pickPackageFile: (context, kind) async => '/tmp/v.venera',
    pickDirectory: (context, {required String title, String? initialPath}) async =>
        title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
    readPackageBytes: (path) async => Uint8List(0),
    decodeVenera: (bytes) async => _emptyPackage(),
    importVeneraPackage: (
      path, {
      required bool guideSaidHasDownloadList,
      required bool modeProcessesDownloads,
    }) async =>
        const UserDataTransferResult(ok: true, message: '包内数据已写入'),
    buildVeneraStaging: ({
      required String rootPath,
      required Map<String, VeneraCoveredItem> coverageIndex,
      void Function(int done, int total)? onProgress,
    }) async =>
        const VeneraStagingResult(total: 2, covered: 1, uncovered: 1),
    applyDownloadRoot: (context, path) async => true,
    syncMatchAfterStaging: ({
      required String rootPath,
      required Map<String, VeneraCoveredItem> coverageIndex,
    }) async {},
    postImportPageBuilder: _postImportStubBuilder,
    moveController: moveController,
    moveProgressPageBuilder: moveProgressPageBuilder,
  );
}

/// 124.14 网络闸门测试用：withDownloadDir 引导页（真实 IO 全走替身，探针可注入，
/// 并记录真正执行到的导入 / 暂存 / 同步 / 应用目录动作）。
ImportGuidePage _networkGateGuide({
  required Future<bool> Function() probe,
  required List<String> calls,
}) {
  return ImportGuidePage(
    networkReachabilityProbe: probe,
    pickPackageFile: (context, kind) async => '/tmp/v.venera',
    pickDirectory: (context, {required String title, String? initialPath}) async =>
        title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
    readPackageBytes: (path) async => Uint8List(0),
    decodeVenera: (bytes) async => _emptyPackage(),
    importVeneraPackage: (
      path, {
      required bool guideSaidHasDownloadList,
      required bool modeProcessesDownloads,
    }) async {
      calls.add('importVeneraPackage');
      return const UserDataTransferResult(ok: true, message: '包内数据已写入');
    },
    buildVeneraStaging: ({
      required String rootPath,
      required Map<String, VeneraCoveredItem> coverageIndex,
      void Function(int done, int total)? onProgress,
    }) async {
      calls.add('buildVeneraStaging');
      return const VeneraStagingResult(total: 2, covered: 1, uncovered: 1);
    },
    applyDownloadRoot: (context, path) async {
      calls.add('applyDownloadRoot');
      return true;
    },
    syncMatchAfterStaging: ({
      required String rootPath,
      required Map<String, VeneraCoveredItem> coverageIndex,
    }) async {
      calls.add('syncMatchAfterStaging');
    },
    postImportPageBuilder: _postImportStubBuilder,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('原项目·无已下载：0→1→2→3→8→9，执行并 pop 回宿主', (tester) async {
    var imported = '';
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async =>
            kind == ImportPackageKind.originalProject
                ? '/tmp/old.picadata'
                : '/tmp/v.venera',
        importOriginalProject: (path) async {
          imported = path;
          return const UserDataTransferResult(
            ok: true,
            message: '全部完成',
            details: <String>['设置已写入', '历史合并 3 条'],
          );
        },
      ),
    );

    expect(find.text(_welcomeTitle), findsOneWidget);
    await _advance(tester);
    expect(find.text(_kindTitle), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.byKey(_nextKey)).onPressed,
      isNull,
      reason: '未选类型不能继续',
    );

    await _tap(tester, 'import-guide-kind-original');
    await _advance(tester);
    expect(find.text(_packageTitle), findsOneWidget);
    await _tap(tester, 'import-guide-pick-package');
    expect(find.text('old.picadata'), findsOneWidget);

    await _advance(tester);
    expect(find.text(_hasDownloadsTitle), findsOneWidget);
    expect(find.text('去设置本应用下载目录'), findsNothing);
    await _tap(tester, 'import-guide-has-downloads-no');

    await _advance(tester);
    expect(find.text('导入完成'), findsOneWidget);
    expect(find.text('全部完成'), findsOneWidget);
    expect(find.text('设置已写入'), findsOneWidget);
    expect(find.text('历史合并 3 条'), findsOneWidget);
    expect(imported, '/tmp/old.picadata');

    await _tap(tester, 'import-guide-result-finish');
    expect(find.byKey(_openKey), findsOneWidget, reason: '完成后回宿主');
    expect(tester.takeException(), isNull);
  });

  testWidgets('原项目·有已下载：0→1→2→3→4，第 4 步出现目录引导按钮', (tester) async {
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/old.picadata',
        importOriginalProject: (_) async =>
            const UserDataTransferResult(ok: false, message: '失败'),
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-original');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-has-downloads-yes');

    // 选「有」后路径从 4 步变 5 步：当前仍在「是否有已下载」步，按钮回到继续。
    expect(find.byKey(_nextKey), findsOneWidget);
    await _advance(tester);
    expect(
      find.byKey(const ValueKey('import-guide-open-download-guide')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·仅数据：0→1→2→5→8→9，不显示覆盖统计', (tester) async {
    var veneraImported = '';
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (path, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads}) async {
          veneraImported = path;
          return const UserDataTransferResult(
            ok: true,
            message: '包内数据已写入',
            details: <String>['收藏 2 个'],
          );
        },
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);

    // 89 §14.14 步骤 3：回答「没有，跳过」后才进入选择导入模式。
    expect(find.text('你有没有在 venera 里存过漫画？'), findsOneWidget);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    expect(find.text(_modeTitle), findsOneWidget);
    expect(find.byKey(_finishKey), findsOneWidget);
    // 骨架最后一步的按钮不受 canAdvance 控制：未选模式时点它会被拦在原地。
    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();
    expect(find.text('请先选择导入模式'), findsOneWidget);
    expect(find.text(_modeTitle), findsOneWidget, reason: '仍在模式步，未进入执行');
    await _tap(tester, 'import-guide-mode-data-only');

    await _advance(tester);
    expect(find.text('导入完成'), findsOneWidget);
    expect(find.text('包内数据已写入'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('import-guide-result-covered')),
      findsNothing,
      reason: '仅数据分支不生成暂存库，不显示覆盖统计',
    );
    expect(veneraImported, '/tmp/v.venera');
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·连同目录：0→1→2→5→6→7→8→9，统计与应用目录都生效',
      (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    String? appliedTarget;
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (path, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads}) async =>
            const UserDataTransferResult(ok: true, message: '包内数据已写入'),
        buildVeneraStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
          void Function(int done, int total)? onProgress,
        }) async {
          onProgress?.call(0, 3);
          onProgress?.call(3, 3);
          return const VeneraStagingResult(
            total: 3,
            covered: 2,
            uncovered: 1,
            warnings: <String>['大小统计失败 1 个'],
          );
        },
        applyDownloadRoot: (context, path) async {
          appliedTarget = path;
          return true;
        },
        // staging 成功后的匹配队列同步：这个用例只验证导入链路，用 no-op 替身
        // 避免在 widget test 的 fakeAsync 里触发真实文件 / SQLite IO。
        syncMatchAfterStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
        }) async {},
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);

    expect(find.text(_sourceTitle), findsOneWidget);
    await _tap(tester, 'import-guide-browse-source');
    expect(find.text('/tmp/venera-root'), findsOneWidget);
    await _advance(tester);

    expect(find.text(_targetTitle), findsOneWidget);
    // 未选本应用下载目录时「继续」禁用（三选 / 开始导入都在它后面）。
    expect(
      tester.widget<FilledButton>(find.byKey(_nextKey)).onPressed,
      isNull,
      reason: '未选本应用下载目录时不能继续，停在目录步',
    );
    expect(find.byKey(_finishKey), findsNothing);
    expect(find.text(_targetTitle), findsOneWidget, reason: '仍在目标目录步');
    await _tap(tester, 'import-guide-browse-target');
    expect(find.text('/tmp/app-root'), findsOneWidget);
    expect(
      find.textContaining('与 venera 下载根不同，可以继续'),
      findsOneWidget,
    );

    await _advanceMoveChoiceLater(tester);
    expect(find.text('导入完成'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('import-guide-result-covered')),
      findsOneWidget,
    );
    expect(find.textContaining('已覆盖 2 条'), findsOneWidget);
    expect(find.textContaining('未覆盖 1 条'), findsOneWidget);
    expect(find.textContaining('大小统计失败 1 个'), findsOneWidget);
    expect(appliedTarget, '/tmp/app-root');
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(kVeneraStagingRootPrefsKey),
      '/tmp/venera-root',
      reason: '暂存根要落盘，否则重启后覆盖标记全部失效',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·连同目录：目标与源相同 → 禁止继续并提示', (tester) async {
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            '/tmp/same-root',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (path, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads}) async =>
            const UserDataTransferResult(ok: true, message: '包内数据已写入'),
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-source');
    await _advance(tester);

    await _tap(tester, 'import-guide-browse-target');
    expect(
      find.textContaining('不能和 venera 下载目录选同一个位置'),
      findsOneWidget,
    );
    expect(
      tester.widget<FilledButton>(find.byKey(_nextKey)).onPressed,
      isNull,
      reason: '源 / 目标相同不能继续',
    );
    expect(find.text(_targetTitle), findsOneWidget, reason: '仍在目标目录步');
    expect(tester.takeException(), isNull);
  });

  testWidgets('360dp + 1.8 倍字号：venera 连同目录路径不溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
      ),
      textScale: 1.8,
    );
    expect(tester.takeException(), isNull);
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-source');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-target');
    expect(tester.takeException(), isNull);
    // 三选页（含选「搬」后的警示文案）在 1.8 倍字号下也不能溢出。
    await _advance(tester);
    expect(find.text(_moveChoiceTitle), findsOneWidget);
    await _tap(tester, 'import-guide-move-move');
    expect(
      find.byKey(const ValueKey('import-guide-move-warning')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('原项目·未回答已下载问题：点开始导入被拦在原地', (tester) async {
    var imported = false;
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/old.picadata',
        importOriginalProject: (path) async {
          imported = true;
          return const UserDataTransferResult(ok: true, message: 'x');
        },
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-original');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    expect(find.text(_hasDownloadsTitle), findsOneWidget);

    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();
    expect(
      find.text('请先回答「有没有以前需要导入的已下载漫画」'),
      findsOneWidget,
    );
    expect(imported, isFalse, reason: '必填项缺失不得进入执行');
    expect(tester.takeException(), isNull);
  });

  testWidgets('首步系统返回：直接 pop 回宿主，不弹退出确认', (tester) async {
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,pickPackageFile: (context, kind) async => null),
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text(_welcomeTitle), findsNothing);
    expect(find.byKey(_openKey), findsOneWidget);
    expect(find.text('退出引导？'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·暂存库构建失败：不中断，仍应用下载目录并显示警告', (tester) async {
    String? appliedTarget;
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (path, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads}) async =>
            const UserDataTransferResult(ok: true, message: '包内数据已写入'),
        buildVeneraStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
          void Function(int done, int total)? onProgress,
        }) async {
          throw StateError('磁盘不可写');
        },
        applyDownloadRoot: (context, path) async {
          appliedTarget = path;
          return true;
        },
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-source');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-target');
    await _advanceMoveChoiceLater(tester);

    expect(
      find.text('导入完成'),
      findsOneWidget,
      reason: '包内数据已成功，不因暂存库失败整体失败',
    );
    expect(find.textContaining('生成暂存库失败'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('import-guide-result-covered')),
      findsNothing,
      reason: '暂存库没建成时不显示覆盖统计（0/0 会误导）',
    );
    expect(appliedTarget, '/tmp/app-root', reason: '下载目录设置不跟着放弃');
    expect(tester.takeException(), isNull);
  });

  testWidgets('原项目导入抛异常：结果页显示失败与原因', (tester) async {
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/old.picadata',
        importOriginalProject: (path) async => throw StateError('包已损坏'),
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-original');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-has-downloads-no');
    await _advance(tester);

    expect(find.text('导入失败'), findsOneWidget);
    expect(find.textContaining('包已损坏'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·解码失败：包内数据仍导入并记警告', (tester) async {
    var veneraImported = false;
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        readPackageBytes: (path) async => throw StateError('不是有效压缩包'),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (path, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads}) async {
          veneraImported = true;
          return const UserDataTransferResult(ok: true, message: '包内数据已写入');
        },
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    await _tap(tester, 'import-guide-mode-data-only');
    await _advance(tester);

    expect(find.text('导入完成'), findsOneWidget);
    expect(find.textContaining('读取数据包失败'), findsOneWidget);
    expect(veneraImported, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·连同目录：staging 成功后同步匹配队列，传下暂存根与覆盖索引', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    String? syncedRoot;
    Map<String, VeneraCoveredItem>? syncedIndex;
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (path, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads}) async =>
            const UserDataTransferResult(ok: true, message: '包内数据已写入'),
        buildVeneraStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
          void Function(int done, int total)? onProgress,
        }) async =>
            const VeneraStagingResult(total: 3, covered: 2, uncovered: 1),
        applyDownloadRoot: (context, path) async => true,
        syncMatchAfterStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
        }) async {
          syncedRoot = rootPath;
          syncedIndex = coverageIndex;
        },
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-source');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-target');
    await _advanceMoveChoiceLater(tester);

    expect(find.text('导入完成'), findsOneWidget);
    expect(syncedRoot, '/tmp/venera-root');
    expect(syncedIndex, isNotNull);
    expect(find.byKey(const ValueKey('import-guide-result-covered')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·连同目录：匹配队列同步失败只记 warning，不阻断导入结果', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    String? appliedTarget;
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (path, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads}) async =>
            const UserDataTransferResult(ok: true, message: '包内数据已写入'),
        buildVeneraStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
          void Function(int done, int total)? onProgress,
        }) async =>
            const VeneraStagingResult(total: 3, covered: 2, uncovered: 1),
        applyDownloadRoot: (context, path) async {
          appliedTarget = path;
          return true;
        },
        syncMatchAfterStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
        }) async {
          throw StateError('匹配库写不进去');
        },
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-source');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-target');
    await _advanceMoveChoiceLater(tester);

    expect(find.text('导入完成'), findsOneWidget);
    expect(find.textContaining('准备匹配列表失败'), findsOneWidget);
    expect(find.textContaining('匹配库写不进去'), findsOneWidget);
    expect(find.textContaining('已覆盖 2 条'), findsOneWidget);
    expect(appliedTarget, '/tmp/app-root', reason: '同步失败不阻断后续下载目录设置');
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·连同目录：结果页出现「看看匹配进度」，点击跳到匹配管理页', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (path, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads}) async =>
            const UserDataTransferResult(ok: true, message: '包内数据已写入'),
        buildVeneraStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
          void Function(int done, int total)? onProgress,
        }) async =>
            const VeneraStagingResult(total: 3, covered: 2, uncovered: 1),
        applyDownloadRoot: (context, path) async => true,
        syncMatchAfterStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
        }) async {},
        matchManagementPageBuilder: (_) =>
            const Scaffold(body: Text('FAKE_MATCH_PAGE')),
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-source');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-target');
    await _advanceMoveChoiceLater(tester);

    expect(find.text('导入完成'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('import-guide-result-match')),
      findsOneWidget,
    );
    expect(find.text('看看匹配进度'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('import-guide-result-match')));
    await tester.pumpAndSettle();
    expect(find.text('FAKE_MATCH_PAGE'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·仅数据：结果页不出现「看看匹配进度」（没有可匹配的下载记录）', (tester) async {
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (path, {required bool guideSaidHasDownloadList, required bool modeProcessesDownloads}) async =>
            const UserDataTransferResult(ok: true, message: '包内数据已写入'),
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    await _tap(tester, 'import-guide-mode-data-only');
    await _advance(tester);

    expect(find.text('导入完成'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('import-guide-result-match')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  // ── 89 §14.14：T5 引导步骤（已下载清单）+ 结果页消费 outcome + 手动选夹 ──────

  VeneraPackage packageWithFolders(Map<String, int> folderItemCounts) {
    return VeneraPackage(
      folders: <VeneraFolder>[
        for (final entry in folderItemCounts.entries)
          VeneraFolder(
            name: entry.key,
            order: 0,
            items: <VeneraFavoriteItem>[
              for (var i = 0; i < entry.value; i++)
                VeneraFavoriteItem(
                  id: '${entry.key}-$i',
                  name: '作品$i',
                  author: '',
                  coverPath: '',
                  type: 2,
                  tags: const <String>[],
                ),
            ],
          ),
      ],
      histories: const <VeneraHistoryRow>[],
      imageFavorites: const <VeneraImageFavoriteRow>[],
      cookieBytes: null,
      sourceData: const <String, Uint8List>{},
      sourceKeys: const <String>[],
      warnings: const <String>[],
    );
  }

  testWidgets('venera·有下载：步骤 3 →「我有下载，继续」→ 步骤 4 见 PicaKeep-已下载 + 复制按钮',
      (tester) async {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          final arguments = call.arguments;
          if (arguments is Map && arguments['text'] is String) {
            copied.add(arguments['text'] as String);
          }
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (
          path, {
          required bool guideSaidHasDownloadList,
          required bool modeProcessesDownloads,
        }) async =>
            const UserDataTransferResult(ok: true, message: '包内数据已写入'),
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);

    // 步骤 3：问题与两个选项。
    expect(find.text('你有没有在 venera 里存过漫画？'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('import-guide-venera-has-downloads-yes')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('import-guide-venera-has-downloads-no')),
      findsOneWidget,
    );
    expect(
      tester.widget<FilledButton>(find.byKey(_nextKey)).onPressed,
      isNull,
      reason: '未回答问题不能继续',
    );

    await _tap(tester, 'import-guide-venera-has-downloads-yes');
    await _advance(tester);

    // 步骤 4：建夹步骤 + 名字 + 复制。
    expect(find.text('在 venera 里建一个「已下载清单」收藏夹'), findsOneWidget);
    expect(find.text('PicaKeep-已下载'), findsOneWidget);
    expect(find.textContaining('① 打开 venera'), findsOneWidget);
    expect(find.textContaining('⑤ 加入那个收藏夹'), findsOneWidget);
    await _tap(tester, 'import-guide-copy-download-list-name');
    expect(copied, <String>['PicaKeep-已下载']);
    expect(find.textContaining('已复制'), findsOneWidget);

    await _advance(tester);
    expect(find.text(_modeTitle), findsOneWidget, reason: '步骤 4 → veneraMode');
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·没有跳过：直接进入 veneraMode，不出现建夹步骤', (tester) async {
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (
          path, {
          required bool guideSaidHasDownloadList,
          required bool modeProcessesDownloads,
        }) async =>
            const UserDataTransferResult(ok: true, message: '包内数据已写入'),
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);

    expect(find.text(_modeTitle), findsOneWidget);
    expect(find.text('在 venera 里建一个「已下载清单」收藏夹'), findsNothing);
    expect(
      find.byKey(const ValueKey('import-guide-copy-download-list-name')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·有下载 + 连同目录：importer 收到 guideSaidHasDownloadList=true / modeProcessesDownloads=true',
      (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    bool? gotGuide;
    bool? gotMode;
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (
          path, {
          required bool guideSaidHasDownloadList,
          required bool modeProcessesDownloads,
        }) async {
          gotGuide = guideSaidHasDownloadList;
          gotMode = modeProcessesDownloads;
          return const UserDataTransferResult(
            ok: true,
            message: '包内数据已写入',
          );
        },
        buildVeneraStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
          void Function(int done, int total)? onProgress,
        }) async =>
            const VeneraStagingResult(total: 1, covered: 0, uncovered: 1),
        applyDownloadRoot: (context, path) async => true,
        syncMatchAfterStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
        }) async {},
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-yes');
    await _advance(tester);
    await _advance(tester); // 步骤 4 → veneraMode
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-source');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-target');
    await _advanceMoveChoiceLater(tester);

    expect(find.text('导入完成'), findsOneWidget);
    expect(gotGuide, isTrue);
    expect(gotMode, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·有下载 + 仅数据：importer 收到 guideSaidHasDownloadList=true / modeProcessesDownloads=false',
      (tester) async {
    bool? gotGuide;
    bool? gotMode;
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (
          path, {
          required bool guideSaidHasDownloadList,
          required bool modeProcessesDownloads,
        }) async {
          gotGuide = guideSaidHasDownloadList;
          gotMode = modeProcessesDownloads;
          return const UserDataTransferResult(
            ok: true,
            message: '包内数据已写入',
          );
        },
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-yes');
    await _advance(tester);
    await _advance(tester); // 步骤 4 → veneraMode
    await _tap(tester, 'import-guide-mode-data-only');
    await _advance(tester);

    expect(find.text('导入完成'), findsOneWidget);
    expect(gotGuide, isTrue);
    expect(gotMode, isFalse);
    // notApplicable：默认 skipped 的 mock 结果不显示「已下载清单」面板。
    expect(
      find.byKey(const ValueKey('import-guide-download-list-missing')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-matched')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('结果页 matched：显示「已认领已下载清单 3 条（收藏夹「PicaKeep-已下载」）」', (tester) async {
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (
          path, {
          required bool guideSaidHasDownloadList,
          required bool modeProcessesDownloads,
        }) async =>
            const UserDataTransferResult(
          ok: true,
          message: '包内数据已写入',
          veneraDownloadListOutcome: VeneraDownloadListOutcome.matched,
          veneraDownloadListEntryCount: 3,
          veneraDownloadList: VeneraDownloadListClaim(
            folderName: 'PicaKeep-已下载',
            entries: <VeneraFavoriteEntryRef>[],
          ),
        ),
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-yes');
    await _advance(tester);
    await _advance(tester); // 步骤 4 → veneraMode
    await _tap(tester, 'import-guide-mode-data-only');
    await _advance(tester);

    expect(find.text('导入完成'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('import-guide-download-list-matched')),
      findsOneWidget,
    );
    expect(
      find.text('已认领已下载清单 3 条（收藏夹「PicaKeep-已下载」）'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-missing')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('结果页 missing：提示 + 手动选择收藏夹（包内夹可选）→ 显示已选清单并写 prefs', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => packageWithFolders(<String, int>{
          '普通收藏': 1,
          '我的下载备份': 3,
        }),
        importVeneraPackage: (
          path, {
          required bool guideSaidHasDownloadList,
          required bool modeProcessesDownloads,
        }) async =>
            const UserDataTransferResult(
          ok: true,
          message: '包内数据已写入',
          veneraDownloadListOutcome: VeneraDownloadListOutcome.missing,
        ),
        buildVeneraStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
          void Function(int done, int total)? onProgress,
        }) async =>
            const VeneraStagingResult(total: 1, covered: 0, uncovered: 1),
        applyDownloadRoot: (context, path) async => true,
        syncMatchAfterStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
        }) async {},
        matchManagementPageBuilder: (pageContext) => Scaffold(
          body: Center(
            child: ElevatedButton(
              key: const ValueKey('test-match-page-change'),
              onPressed: () async {
                final p = await SharedPreferences.getInstance();
                await p.setString(
                  kVeneraManualDownloadListPrefsKey,
                  VeneraManualDownloadListSelection(
                    rootPath: normalizeVeneraMatchRoot('/tmp/venera-root'),
                    folderName: '匹配页改过的新夹',
                    entryCount: 7,
                    source: veneraManualDownloadListSourceLocal,
                  ).encode(),
                );
                if (pageContext.mounted) Navigator.of(pageContext).pop();
              },
              child: const Text('匹配页改选择并返回'),
            ),
          ),
        ),
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-yes');
    await _advance(tester);
    await _advance(tester); // 步骤 4 → veneraMode
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-source');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-target');
    await _advanceMoveChoiceLater(tester);

    expect(find.text('导入完成'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('import-guide-download-list-missing')),
      findsOneWidget,
    );
    expect(
      find.textContaining('没找到 PicaKeep-已下载 这个收藏夹，名字对不对？还是没把已下载加进去？'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual')),
      findsOneWidget,
    );

    await _tap(tester, 'import-guide-download-list-manual');
    // 选项来自包内收藏夹（夹名 + 条数）。
    expect(
      find.byKey(const ValueKey('venera-manual-folder-option-普通收藏')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('venera-manual-folder-option-我的下载备份')),
      findsOneWidget,
    );
    expect(find.text('3 条'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('venera-manual-folder-option-我的下载备份')),
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'venera-manual-folder-confirm');

    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-selected')),
      findsOneWidget,
    );
    expect(
      find.text('手动选择的已下载清单：我的下载备份（3 条）'),
      findsOneWidget,
    );

    final prefs = await SharedPreferences.getInstance();
    final saved = VeneraManualDownloadListSelection.tryParse(
      prefs.getString(kVeneraManualDownloadListPrefsKey),
    );
    expect(saved, isNotNull);
    expect(saved!.folderName, '我的下载备份');
    expect(saved.entryCount, 3);
    expect(saved.source, veneraManualDownloadListSourcePackage);
    expect(saved.rootPath, normalizeVeneraMatchRoot('/tmp/venera-root'));

    // ── 清除：删 prefs、隐藏已选清单与「清除」按钮，missing 提示仍在、可重选 ──
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-clear')),
      findsOneWidget,
    );
    await _tap(tester, 'import-guide-download-list-manual-clear');
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-selected')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-clear')),
      findsNothing,
    );
    expect(prefs.getString(kVeneraManualDownloadListPrefsKey), isNull);
    expect(find.text('已清除手动选择'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual')),
      findsOneWidget,
    );

    // ── 守卫：匹配页把选择改成了本地夹 → 引导页的「清除」不删别人的选择，
    //    只按 prefs 刷新展示，并提示去匹配页管理 ──
    await _tap(tester, 'import-guide-download-list-manual');
    await tester.tap(
      find.byKey(const ValueKey('venera-manual-folder-option-普通收藏')),
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'venera-manual-folder-confirm');
    final elsewhere = VeneraManualDownloadListSelection(
      rootPath: normalizeVeneraMatchRoot('/tmp/venera-root'),
      folderName: '匹配页选的本地夹',
      entryCount: 5,
      source: veneraManualDownloadListSourceLocal,
    );
    await prefs.setString(
      kVeneraManualDownloadListPrefsKey,
      elsewhere.encode(),
    );
    await _tap(tester, 'import-guide-download-list-manual-clear');
    expect(
      find.text('手动选择的已下载清单：匹配页选的本地夹（5 条）'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-clear')),
      findsNothing,
      reason: '本地夹选择的线索回滚在匹配页做，引导页不提供清除',
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-elsewhere')),
      findsOneWidget,
    );
    final guarded = VeneraManualDownloadListSelection.tryParse(
      prefs.getString(kVeneraManualDownloadListPrefsKey),
    );
    expect(guarded, isNotNull);
    expect(guarded!.folderName, '匹配页选的本地夹');
    expect(guarded.source, veneraManualDownloadListSourceLocal);

    // ── 去匹配页改了选择再返回：结果页按 prefs 刷新展示（不留在旧值）──
    await _tap(tester, 'import-guide-result-match');
    expect(
      find.byKey(const ValueKey('test-match-page-change')),
      findsOneWidget,
    );
    await _tap(tester, 'test-match-page-change');
    expect(
      find.text('手动选择的已下载清单：匹配页改过的新夹（7 条）'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-elsewhere')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-clear')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('local 选择态（匹配页设的本地夹）：结果页隐藏「手动选择收藏夹」，只展示并指路回匹配页',
      (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final localSelection = VeneraManualDownloadListSelection(
      rootPath: normalizeVeneraMatchRoot('/tmp/venera-root'),
      folderName: '匹配页选的本地夹',
      entryCount: 5,
      source: veneraManualDownloadListSourceLocal,
    );
    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => packageWithFolders(<String, int>{
          '普通收藏': 1,
        }),
        importVeneraPackage: (
          path, {
          required bool guideSaidHasDownloadList,
          required bool modeProcessesDownloads,
        }) async =>
            const UserDataTransferResult(
          ok: true,
          message: '包内数据已写入',
          veneraDownloadListOutcome: VeneraDownloadListOutcome.missing,
        ),
        buildVeneraStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
          void Function(int done, int total)? onProgress,
        }) async =>
            const VeneraStagingResult(total: 1, covered: 0, uncovered: 1),
        applyDownloadRoot: (context, path) async => true,
        syncMatchAfterStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
        }) async {},
        matchManagementPageBuilder: (pageContext) => Scaffold(
          body: Center(
            child: ElevatedButton(
              key: const ValueKey('test-match-page-set-local-and-back'),
              onPressed: () async {
                final p = await SharedPreferences.getInstance();
                await p.setString(
                  kVeneraManualDownloadListPrefsKey,
                  localSelection.encode(),
                );
                if (pageContext.mounted) Navigator.of(pageContext).pop();
              },
              child: const Text('设为本地选择并返回'),
            ),
          ),
        ),
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-yes');
    await _advance(tester);
    await _advance(tester); // 步骤 4 → veneraMode
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-source');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-target');
    await _advanceMoveChoiceLater(tester);

    // 还没有 local 选择：missing 面板照常给「手动选择收藏夹」入口。
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual')),
      findsOneWidget,
    );

    // 去匹配页设了一个本地夹选择再返回（_openMatchProgress 会按 prefs 刷新）。
    await _tap(tester, 'import-guide-result-match');
    await _tap(tester, 'test-match-page-set-local-and-back');

    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-selected')),
      findsOneWidget,
    );
    expect(
      find.text('手动选择的已下载清单：匹配页选的本地夹（5 条）'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-elsewhere')),
      findsOneWidget,
    );
    expect(
      find.text('这个选择是在匹配页设置的；要更换或清除，请回匹配页操作。'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual')),
      findsNothing,
      reason: 'local 选择态不再给选夹入口：否则改选包内夹只覆盖 prefs、不动线索',
    );
    expect(find.text('手动选择收藏夹'), findsNothing);
    expect(
      find.byKey(const ValueKey('import-guide-download-list-manual-clear')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('import-guide-download-list-missing')),
      findsOneWidget,
    );
    final prefs = await SharedPreferences.getInstance();
    final saved = VeneraManualDownloadListSelection.tryParse(
      prefs.getString(kVeneraManualDownloadListPrefsKey),
    );
    expect(saved, isNotNull);
    expect(saved!.folderName, '匹配页选的本地夹');
    expect(saved.source, veneraManualDownloadListSourceLocal);
    expect(tester.takeException(), isNull);
  });

  testWidgets('venera·连同目录：选定后两个目录都补 .nomedia（已有的不动）', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    // 注意：testWidgets 的 FakeAsync 里 `await createTemp()` 这类真实异步 IO
    // 不会完成 → 必须全部用同步版。
    final temp = Directory(
      p.join(
        Directory.systemTemp.path,
        'pk_guide_nomedia_${DateTime.now().microsecondsSinceEpoch}',
      ),
    )..createSync(recursive: true);
    addTearDown(() {
      try {
        temp.deleteSync(recursive: true);
      } catch (_) {}
    });
    final source = Directory(p.join(temp.path, 'venera-root'))..createSync();
    final target = Directory(p.join(temp.path, 'app-root'))..createSync();
    // target 已有 .nomedia（内容不动）；source 没有 → 应被补上。
    File(p.join(target.path, '.nomedia')).writeAsStringSync('keep');
    File(p.join(source.path, 'placeholder.txt')).writeAsStringSync('x');

    await _open(
      tester,
      ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {
          required String title,
          String? initialPath,
        }) async =>
            title.contains('venera') ? source.path : target.path,
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async => _emptyPackage(),
        importVeneraPackage: (path,
                {required bool guideSaidHasDownloadList,
                required bool modeProcessesDownloads}) async =>
            const UserDataTransferResult(ok: true, message: '包内数据已写入'),
        buildVeneraStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
          void Function(int done, int total)? onProgress,
        }) async =>
            const VeneraStagingResult(total: 1, covered: 1, uncovered: 0),
        applyDownloadRoot: (context, path) async => true,
        syncMatchAfterStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
        }) async {},
      ),
    );
    await _advance(tester);
    await _tap(tester, 'import-guide-kind-venera');
    await _advance(tester);
    await _tap(tester, 'import-guide-pick-package');
    await _advance(tester);
    await _tap(tester, 'import-guide-venera-has-downloads-no');
    await _advance(tester);
    await _tap(tester, 'import-guide-mode-with-dir');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-source');
    await _advance(tester);
    await _tap(tester, 'import-guide-browse-target');
    await _advanceMoveChoiceLater(tester);

    expect(find.text('导入完成'), findsOneWidget);
    expect(File(p.join(source.path, '.nomedia')).existsSync(), isTrue);
    expect(File(p.join(target.path, '.nomedia')).readAsStringSync(), 'keep');
    expect(File(p.join(source.path, 'placeholder.txt')).existsSync(), isTrue);
    expect(tester.takeException(), isNull);
  });

  group('引导三选：搬 / 不搬 / 以后再说（89 §15.9 / T7）', () {
    testWidgets('venera·仅数据：流程里没有「是否搬到本应用下载目录」三选步骤', (tester) async {
      await _open(
        tester,
        ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: _postImportStubBuilder,
          pickPackageFile: (context, kind) async => '/tmp/v.venera',
          readPackageBytes: (path) async => Uint8List(0),
          decodeVenera: (bytes) async => _emptyPackage(),
          importVeneraPackage: (
            path, {
            required bool guideSaidHasDownloadList,
            required bool modeProcessesDownloads,
          }) async =>
              const UserDataTransferResult(ok: true, message: '包内数据已写入'),
        ),
      );
      await _advance(tester);
      await _tap(tester, 'import-guide-kind-venera');
      await _advance(tester);
      await _tap(tester, 'import-guide-pick-package');
      await _advance(tester);
      await _tap(tester, 'import-guide-venera-has-downloads-no');
      await _advance(tester);
      await _tap(tester, 'import-guide-mode-data-only');
      await _advance(tester);

      expect(find.text(_moveChoiceTitle), findsNothing);
      expect(find.byKey(const ValueKey('import-guide-move-move')), findsNothing);
      expect(find.byKey(const ValueKey('import-guide-move-keep')), findsNothing);
      expect(find.text('导入完成'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('三选：只对连同目录出现；未选点开始导入被拦；选「搬」显示提示并写 prefs', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await _open(tester, _withDirGuide());
      await _walkToMoveChoice(tester);

      expect(find.text(_moveChoiceTitle), findsOneWidget);
      expect(find.byKey(const ValueKey('import-guide-move-move')), findsOneWidget);
      expect(find.byKey(const ValueKey('import-guide-move-keep')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('import-guide-move-later')),
        findsOneWidget,
      );
      expect(find.text('搬'), findsOneWidget);
      expect(find.text('不搬'), findsOneWidget);
      expect(find.text('以后再说'), findsOneWidget);
      expect(find.byKey(const ValueKey('import-guide-move-warning')), findsNothing);

      // 未选三选：点「开始导入」被拦在原地（不进入结果页）。
      await tester.tap(find.byKey(_finishKey));
      await tester.pumpAndSettle();
      expect(
        find.text('请先选择要不要把已下载的作品搬到本应用下载目录'),
        findsOneWidget,
      );
      expect(find.text(_moveChoiceTitle), findsOneWidget);
      expect(find.text('导入完成'), findsNothing);

      // 选「搬」：出现提示文案、写 prefs；拦截提示清掉。
      await _tap(tester, 'import-guide-move-move');
      expect(
        find.byKey(const ValueKey('import-guide-move-warning')),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          '搬到本应用下载目录后，venera 原应用里将不再显示这些已下载条目（可能显示为空白）。',
        ),
        findsOneWidget,
      );
      expect(
        find.text('请先选择要不要把已下载的作品搬到本应用下载目录'),
        findsNothing,
      );
      var prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kVeneraImportMoveChoicePrefsKey), 'move');
      expect(await loadVeneraImportMoveChoice(), VeneraImportMoveChoice.move);

      // 选「不搬」：提示消失、prefs 更新。
      await _tap(tester, 'import-guide-move-keep');
      expect(find.byKey(const ValueKey('import-guide-move-warning')), findsNothing);
      prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kVeneraImportMoveChoicePrefsKey), 'keep');

      // 选「以后再说」：prefs 更新。
      await _tap(tester, 'import-guide-move-later');
      prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kVeneraImportMoveChoicePrefsKey), 'later');
      expect(await loadVeneraImportMoveChoice(), VeneraImportMoveChoice.later);
      expect(tester.takeException(), isNull);
    });

    testWidgets('三选·选「搬」：导入完成后启动控制器并进真实进度页；完成后回结果页', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final engine = _RecordingMoveEngine(entries: <VeneraMoveEntry>[
        _movableEntry('nhentai901', '搬的作品'),
      ]);
      final controller = _moveControllerFor(engine);
      await _open(tester, _withDirGuide(moveController: controller));
      await _walkToMoveChoice(tester);
      await _tap(tester, 'import-guide-move-move');
      await tester.tap(find.byKey(_finishKey));
      await tester.pumpAndSettle();

      // 真实进度页（默认 builder）接管：已完成 → 显示汇总。
      expect(find.text('搬迁完成'), findsOneWidget);
      expect(
        find.text('共 1 条：搬了 1 条 / 跳过 0 条 / 失败 0 条'),
        findsOneWidget,
      );
      expect(controller.status, VeneraMoveStatus.done);
      expect(controller.result?.moved, 1);
      expect(engine.calls, contains('listMovableEntries'));
      expect(engine.calls, contains('moveAll'));
      expect(
        engine.roots,
        contains('/tmp/venera-root -> /tmp/app-root'),
        reason: '引导里选好的源 / 目标目录要传给控制器',
      );

      // 完成 → 回导入页；124 §124.16 起连同目录导入完成后会先进「更新信息 +
      // 匹配」页（这里替身），关掉替身才回到结果页。
      await tester.tap(find.byKey(const ValueKey('venera-move-done')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('post-import-stub')), findsOneWidget);
      await _closePostImportStubIfShown(tester);
      expect(find.text('导入完成'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('三选·选「不搬」：导入完成不启动搬迁，直接结果页', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final engine = _RecordingMoveEngine(entries: <VeneraMoveEntry>[
        _movableEntry('nhentai901', '搬的作品'),
      ]);
      final controller = _moveControllerFor(engine);
      await _open(tester, _withDirGuide(moveController: controller));
      await _walkToMoveChoice(tester);
      await _tap(tester, 'import-guide-move-keep');
      await _advance(tester);

      expect(find.text('导入完成'), findsOneWidget);
      expect(engine.calls, isEmpty, reason: '「不搬」不启动搬迁');
      expect(controller.status, VeneraMoveStatus.idle);
      expect(tester.takeException(), isNull);
    });

    testWidgets('三选·选「以后再说」：不触发搬迁，直接结果页', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final engine = _RecordingMoveEngine(entries: <VeneraMoveEntry>[
        _movableEntry('nhentai901', '搬的作品'),
      ]);
      final controller = _moveControllerFor(engine);
      await _open(tester, _withDirGuide(moveController: controller));
      await _walkToMoveChoice(tester);
      await _tap(tester, 'import-guide-move-later');
      await _advance(tester);

      expect(find.text('导入完成'), findsOneWidget);
      expect(engine.calls, isEmpty, reason: '「以后再说」= 不搬');
      expect(controller.status, VeneraMoveStatus.idle);
      expect(tester.takeException(), isNull);
    });

    testWidgets('三选·选「搬」但无可搬条目：仍进进度页并显示「没有可搬的条目」', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final engine = _RecordingMoveEngine();
      final controller = _moveControllerFor(engine);
      await _open(tester, _withDirGuide(moveController: controller));
      await _walkToMoveChoice(tester);
      await _tap(tester, 'import-guide-move-move');
      await tester.tap(find.byKey(_finishKey));
      await tester.pumpAndSettle();

      expect(find.text('没有可搬的条目'), findsOneWidget);
      expect(engine.calls, contains('moveAll'));
      await tester.tap(find.byKey(const ValueKey('venera-move-done')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('post-import-stub')), findsOneWidget);
      await _closePostImportStubIfShown(tester);
      expect(find.text('导入完成'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  test('loadVeneraImportMoveChoice：读取 / 未知值 / 未选 → null', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      kVeneraImportMoveChoicePrefsKey: 'move',
    });
    expect(await loadVeneraImportMoveChoice(), VeneraImportMoveChoice.move);
    SharedPreferences.setMockInitialValues(<String, Object>{
      kVeneraImportMoveChoicePrefsKey: '某个未知值',
    });
    expect(await loadVeneraImportMoveChoice(), isNull);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    expect(await loadVeneraImportMoveChoice(), isNull);
  });

  group('124.14 网络可用性闸门（只对 withDownloadDir，在导入包内数据前）', () {
    testWidgets('连同目录：网络不通 → 暂停在检查网络可用性… → 点继续重探通过才导入',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final calls = <String>[];
      var probeCalls = 0;
      await _open(
        tester,
        _networkGateGuide(
          calls: calls,
          probe: () async {
            probeCalls++;
            return probeCalls >= 2;
          },
        ),
      );
      await _walkToMoveChoice(tester);
      await _tap(tester, 'import-guide-move-later');
      await tester.tap(find.byKey(_finishKey));
      await _pumpPaused(tester);

      // 第一次探针不通：停在暂停框，尚未导入包内数据 / 建暂存库 / 写下载目录。
      expect(
        find.byKey(const ValueKey('import-guide-network-unavailable-dialog')),
        findsOneWidget,
      );
      expect(find.text('网络不可用'), findsOneWidget);
      expect(find.text('检查网络可用性…'), findsOneWidget, reason: '停在检查阶段');
      expect(probeCalls, 1);
      expect(calls, isEmpty, reason: '网络不通时不得进入导入包内数据及之后步骤');

      // 点「继续」→ 重新探针（第二次 true）→ 才继续原导入流程。
      await tester.tap(
        find.byKey(const ValueKey('import-guide-network-continue')),
      );
      await tester.pumpAndSettle();
      await _closePostImportStubIfShown(tester);

      expect(
        find.byKey(const ValueKey('import-guide-network-unavailable-dialog')),
        findsNothing,
      );
      expect(probeCalls, 2);
      expect(
        calls,
        <String>[
          'importVeneraPackage',
          'buildVeneraStaging',
          'syncMatchAfterStaging',
          'applyDownloadRoot',
        ],
      );
      expect(find.text('导入完成'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('连同目录：网络不通点取消 → 中止导入并回到「开始导入」步，已选保留可再试',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final calls = <String>[];
      var reachable = false;
      await _open(
        tester,
        _networkGateGuide(calls: calls, probe: () async => reachable),
      );
      await _walkToMoveChoice(tester);
      await _tap(tester, 'import-guide-move-later');
      await tester.tap(find.byKey(_finishKey));
      await _pumpPaused(tester);
      expect(
        find.byKey(const ValueKey('import-guide-network-unavailable-dialog')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey('import-guide-network-cancel')),
      );
      await tester.pumpAndSettle();

      // 取消 = 中止导入：不写库、不进结果页，回到最后一步并保留已选内容。
      expect(calls, isEmpty, reason: '取消后不导入包内数据、不建暂存库、不写下载目录');
      expect(
        find.byKey(const ValueKey('import-guide-network-unavailable-dialog')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('import-guide-running')), findsNothing);
      expect(find.byKey(const ValueKey('import-guide-result')), findsNothing);
      expect(find.text(_moveChoiceTitle), findsOneWidget, reason: '回到最后一步');
      expect(find.byKey(_finishKey), findsOneWidget);
      expect(find.text('已取消导入：网络不可用，未开始导入。'), findsOneWidget);

      // 已选内容都在：网络恢复后直接再点「开始导入」即可跑完原流程。
      reachable = true;
      await tester.tap(find.byKey(_finishKey));
      await tester.pumpAndSettle();
      await _closePostImportStubIfShown(tester);
      expect(
        find.byKey(const ValueKey('import-guide-network-unavailable-dialog')),
        findsNothing,
      );
      expect(find.text('导入完成'), findsOneWidget);
      expect(
        calls,
        <String>[
          'importVeneraPackage',
          'buildVeneraStaging',
          'syncMatchAfterStaging',
          'applyDownloadRoot',
        ],
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('连同目录：网络通（探针 true）→ 不弹暂停框，直接按原流程导入',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final calls = <String>[];
      var probeCalls = 0;
      await _open(
        tester,
        _networkGateGuide(
          calls: calls,
          probe: () async {
            probeCalls++;
            return true;
          },
        ),
      );
      await _walkToMoveChoice(tester);
      await _tap(tester, 'import-guide-move-later');
      await tester.tap(find.byKey(_finishKey));
      await tester.pumpAndSettle();
      await _closePostImportStubIfShown(tester);

      expect(probeCalls, 1, reason: '有网时只探一次');
      expect(
        find.byKey(const ValueKey('import-guide-network-unavailable-dialog')),
        findsNothing,
      );
      expect(find.text('导入完成'), findsOneWidget);
      expect(
        calls,
        <String>[
          'importVeneraPackage',
          'buildVeneraStaging',
          'syncMatchAfterStaging',
          'applyDownloadRoot',
        ],
        reason: '通过时行为与原流程一致',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('仅导入数据（dataOnly）：不触发网络探针，无网络也直接导入成功',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      var probeCalls = 0;
      var imported = false;
      await _open(
        tester,
        ImportGuidePage(
          networkReachabilityProbe: () async {
            probeCalls++;
            return false; // 即使断网也不该被问到
          },
          pickPackageFile: (context, kind) async => '/tmp/v.venera',
          readPackageBytes: (path) async => Uint8List(0),
          decodeVenera: (bytes) async => _emptyPackage(),
          importVeneraPackage: (
            path, {
            required bool guideSaidHasDownloadList,
            required bool modeProcessesDownloads,
          }) async {
            imported = true;
            return const UserDataTransferResult(
              ok: true,
              message: '包内数据已写入',
            );
          },
        ),
      );
      await _advance(tester);
      await _tap(tester, 'import-guide-kind-venera');
      await _advance(tester);
      await _tap(tester, 'import-guide-pick-package');
      await _advance(tester);
      await _tap(tester, 'import-guide-venera-has-downloads-no');
      await _advance(tester);
      await _tap(tester, 'import-guide-mode-data-only');
      await _advance(tester);

      expect(find.text('导入完成'), findsOneWidget);
      expect(imported, isTrue);
      expect(probeCalls, 0, reason: '仅导入数据不联网，不做网络闸门');
      expect(
        find.byKey(const ValueKey('import-guide-network-unavailable-dialog')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('124.16 导入完成 → 更新信息 + 匹配收尾流程（导入页接线）', () {
    /// 真实新页（不注入 postImportPageBuilder）的「更新信息」替身：记录夹名、
    /// 同步回进度，立刻完成；不触网络 / 本地库。
    VeneraPostImportUpdateRunner fakeUpdateRunner(List<String> folders) {
      return (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        folders.add(folder);
        onProgress?.call(0, 1);
        onProgress?.call(1, 1);
        return const LocalFavoriteUpdateReport(
          total: 1,
          updated: 1,
          unchanged: 0,
          unsupported: 0,
          failed: 0,
          cancelled: false,
        );
      };
    }

    /// 走 venera · 连同下载目录 到最后三选 → 选「以后再说」→ 开始导入。
    Future<void> finishWithDirImport(WidgetTester tester) async {
      await _walkToMoveChoice(tester);
      await _tap(tester, 'import-guide-move-later');
      await tester.tap(find.byKey(_finishKey));
      await tester.pumpAndSettle();
    }

    ImportGuidePage withDirPage({
      required UserDataTransferResult importResult,
      VeneraPackage? package,
      VeneraPostImportUpdateRunner? updateRunner,
      VeneraPostImportFolderPicker? folderPicker,
      WidgetBuilder? postImportPageBuilder,
    }) {
      return ImportGuidePage(
        networkReachabilityProbe: () async => true,
        postImportPageBuilder: postImportPageBuilder,
        postImportUpdateRunner: updateRunner,
        postImportFolderPicker: folderPicker,
        pickPackageFile: (context, kind) async => '/tmp/v.venera',
        pickDirectory: (context, {required String title, String? initialPath}) async =>
            title.contains('venera') ? '/tmp/venera-root' : '/tmp/app-root',
        readPackageBytes: (path) async => Uint8List(0),
        decodeVenera: (bytes) async =>
            package ?? packageWithFolders(<String, int>{'我的下载备份': 3}),
        importVeneraPackage: (
          path, {
          required bool guideSaidHasDownloadList,
          required bool modeProcessesDownloads,
        }) async =>
            importResult,
        buildVeneraStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
          void Function(int done, int total)? onProgress,
        }) async =>
            const VeneraStagingResult(total: 2, covered: 1, uncovered: 1),
        applyDownloadRoot: (context, path) async => true,
        syncMatchAfterStaging: ({
          required String rootPath,
          required Map<String, VeneraCoveredItem> coverageIndex,
        }) async {},
      );
    }

    const matchedResult = UserDataTransferResult(
      ok: true,
      message: '导入完成',
      veneraDownloadListOutcome: VeneraDownloadListOutcome.matched,
      veneraDownloadListEntryCount: 3,
      veneraDownloadList: VeneraDownloadListClaim(
        folderName: 'PicaKeep-已下载',
        entries: <VeneraFavoriteEntryRef>[],
      ),
    );
    const missingResult = UserDataTransferResult(
      ok: true,
      message: '导入完成',
      veneraDownloadListOutcome: VeneraDownloadListOutcome.missing,
    );

    testWidgets('结果页精简：无重复副标题、✓ 图标与标题同一行、已下载清单卡片保留',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await _open(
        tester,
        ImportGuidePage(
          networkReachabilityProbe: () async => true,
          postImportPageBuilder: _postImportStubBuilder,
          pickPackageFile: (context, kind) async => '/tmp/v.venera',
          readPackageBytes: (path) async => Uint8List(0),
          decodeVenera: (bytes) async =>
              packageWithFolders(<String, int>{'我的下载备份': 3}),
          importVeneraPackage: (
            path, {
            required bool guideSaidHasDownloadList,
            required bool modeProcessesDownloads,
          }) async =>
              const UserDataTransferResult(
            ok: true,
            message: '导入完成',
            veneraDownloadListOutcome: VeneraDownloadListOutcome.missing,
          ),
        ),
      );
      await _advance(tester);
      await _tap(tester, 'import-guide-kind-venera');
      await _advance(tester);
      await _tap(tester, 'import-guide-pick-package');
      await _advance(tester);
      await _tap(tester, 'import-guide-venera-has-downloads-yes');
      await _advance(tester);
      await _advance(tester); // 步骤 4 → veneraMode
      await _tap(tester, 'import-guide-mode-data-only');
      await _advance(tester);

      // ① 副标题「导入完成」不再重复出现：全文只有大标题一处「导入完成」。
      expect(find.text('导入完成'), findsOneWidget);
      expect(find.byKey(const ValueKey('import-guide-result-message')),
          findsNothing);
      // ② ✓ 图标与标题在同一行（同一个 header Row 的子孙）。
      final header = find.byKey(const ValueKey('import-guide-result-header'));
      final icon = find.byKey(const ValueKey('import-guide-result-icon'));
      final title = find.byKey(const ValueKey('import-guide-result-title'));
      expect(find.descendant(of: header, matching: icon), findsOneWidget);
      expect(find.descendant(of: header, matching: title), findsOneWidget);
      expect(
        find.descendant(
          of: find.ancestor(of: icon, matching: find.byType(Row)).first,
          matching: title,
        ),
        findsOneWidget,
        reason: '图标与标题同行（同一 Row）',
      );
      expect(tester.widget<Text>(title).data, '导入完成');
      expect(tester.widget<Icon>(icon).icon, Icons.check_circle_outline);
      // ③ 已下载清单卡片保留（没找到提示 + 手动选择收藏夹按钮）。
      expect(
        find.byKey(const ValueKey('import-guide-download-list-missing')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('import-guide-download-list-manual')),
        findsOneWidget,
      );
      expect(find.text('手动选择收藏夹'), findsOneWidget);
      expect(find.byKey(const ValueKey('post-import-stub')), findsNothing,
          reason: '仅导入数据（dataOnly）不走后流程页');
      expect(tester.takeException(), isNull);
    });

    testWidgets('连同目录：导入完成后进后流程页；「完成」连导入页一起关闭回宿主',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await _open(tester, _withDirGuide());
      await finishWithDirImport(tester);

      expect(
        find.byKey(const ValueKey('post-import-stub')),
        findsOneWidget,
        reason: '导入完成后先进入「更新信息 + 匹配」页',
      );
      expect(find.byKey(const ValueKey('import-guide-result')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('post-import-stub-finish')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('post-import-stub')), findsNothing);
      expect(find.byKey(const ValueKey('import-guide-result')), findsNothing,
          reason: '进度页「完成」连导入页一起关');
      expect(find.byKey(_openKey), findsOneWidget, reason: '回到宿主');
      expect(tester.takeException(), isNull);
    });

    testWidgets('自动认领到已下载清单：直接进真实进度页（不手选），跑更新信息后完成回宿主',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final folders = <String>[];
      await _open(
        tester,
        withDirPage(
          importResult: matchedResult,
          package: packageWithFolders(<String, int>{'普通收藏': 1}),
          updateRunner: fakeUpdateRunner(folders),
        ),
      );
      await finishWithDirImport(tester);

      expect(
        find.byKey(const ValueKey('venera-post-import-pick-title')),
        findsNothing,
        reason: '自动认领到清单夹 → 不再手选',
      );
      expect(find.byKey(const ValueKey('venera-post-import-title')),
          findsOneWidget);
      expect(find.text('已下载清单收藏夹：PicaKeep-已下载'), findsOneWidget);
      expect(folders, <String>['PicaKeep-已下载']);
      expect(find.byKey(const ValueKey('venera-post-import-finish')),
          findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('venera-post-import-finish')));
      await tester.pumpAndSettle();
      expect(find.byKey(_openKey), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('没找到已下载清单：先进手选页（包内夹候选）→ 选夹写 prefs → 进度页 → 完成回宿主',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final folders = <String>[];
      VeneraDownloadListFolderOption? picked;
      await _open(
        tester,
        withDirPage(
          importResult: missingResult,
          package: packageWithFolders(<String, int>{
            '普通收藏': 1,
            '我的下载备份': 3,
          }),
          updateRunner: fakeUpdateRunner(folders),
          folderPicker: (
            BuildContext context, {
            required List<VeneraDownloadListFolderOption> options,
            String? currentFolderName,
            String? description,
          }) async {
            expect(
              options.map((option) => option.folderName),
              <String>['普通收藏', '我的下载备份'],
              reason: '候选来自导入包内的收藏夹',
            );
            picked = options.last;
            return options.last;
          },
        ),
      );
      await finishWithDirImport(tester);

      expect(
        find.byKey(const ValueKey('venera-post-import-pick-title')),
        findsOneWidget,
        reason: '没找到清单且没选过 → 先手选页',
      );
      expect(picked, isNull);
      expect(folders, isEmpty, reason: '手选前不跑更新信息');
      await tester.tap(
        find.byKey(const ValueKey('venera-post-import-pick-folder')),
      );
      await tester.pumpAndSettle();
      expect(picked?.folderName, '我的下载备份');
      final saved =
          await loadVeneraManualDownloadListSelection(rootPath: '/tmp/venera-root');
      expect(saved, isNotNull);
      expect(saved!.folderName, '我的下载备份');
      expect(saved.source, veneraManualDownloadListSourcePackage);
      expect(folders, <String>['我的下载备份']);
      expect(find.byKey(const ValueKey('venera-post-import-title')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('venera-post-import-finish')),
          findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('venera-post-import-finish')));
      await tester.pumpAndSettle();
      expect(find.byKey(_openKey), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('已保存的手动选择（匹配页设的本地夹）：直接进度页用所选夹，不再手选',
        (tester) async {
      final selection = VeneraManualDownloadListSelection(
        rootPath: normalizeVeneraMatchRoot('/tmp/venera-root'),
        folderName: '匹配页选的本地夹',
        entryCount: 5,
        source: veneraManualDownloadListSourceLocal,
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraManualDownloadListPrefsKey: selection.encode(),
      });
      final folders = <String>[];
      await _open(
        tester,
        withDirPage(
          importResult: missingResult,
          updateRunner: fakeUpdateRunner(folders),
        ),
      );
      await finishWithDirImport(tester);

      expect(
        find.byKey(const ValueKey('venera-post-import-pick-title')),
        findsNothing,
        reason: '已有手动选择 → 不再手选',
      );
      expect(find.text('已下载清单收藏夹：匹配页选的本地夹'), findsOneWidget);
      expect(folders, <String>['匹配页选的本地夹']);
      expect(find.byKey(const ValueKey('venera-post-import-finish')),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('导入失败（ok=false）：不进后流程页，结果页保留失败原因与图标同行',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await _open(
        tester,
        withDirPage(
          importResult: const UserDataTransferResult(
            ok: false,
            message: '导入失败：存储空间不足',
          ),
          postImportPageBuilder: _postImportStubBuilder,
        ),
      );
      await finishWithDirImport(tester);

      expect(find.byKey(const ValueKey('post-import-stub')), findsNothing,
          reason: '导入失败不进「更新信息 + 匹配」页');
      expect(find.byKey(const ValueKey('import-guide-result')), findsOneWidget);
      expect(find.text('导入失败'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('import-guide-result-message')),
        findsOneWidget,
        reason: '失败原因与标题不同 → 副标题保留',
      );
      expect(find.text('导入失败：存储空间不足'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('import-guide-result-header')),
          matching: find.byKey(const ValueKey('import-guide-result-icon')),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
