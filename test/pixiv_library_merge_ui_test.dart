// 126 G 组：Pixiv 下载根合并的用户可见闭环（设置入口、只读预检、确认、
// 进度/后台/返回/停止、结束态、持久报告、逐项保留、残留查看与导出、安全放弃、
// 启动恢复 Host、M2 文案条件化、图片收藏 HistoryWriteBlocked 提示）。
//
// 所有用例只用隔离临时目录 / fake runner / 注入观察源；不触碰真实 App.dataPath
// 用户数据，不启动真实合并、绝不执行真实用户库迁移。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_favorites.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/onboarding_settings.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/pixiv_download_root.dart';
import 'package:picakeep/foundation/pixiv_library_merge.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:picakeep/foundation/pixiv_library_merge_history_barrier.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_residue.dart';
import 'package:picakeep/foundation/pixiv_library_merge_space.dart';
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';
import 'package:picakeep/pages/auth_page.dart';
import 'package:picakeep/pages/image_favorites.dart';
import 'package:picakeep/pages/main_page.dart';
import 'package:picakeep/pages/onboarding/onboarding_page.dart';
import 'package:picakeep/pages/settings/pixiv_library_merge_directory_picker.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart' as sqlite3;

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

class _FakeTaskObservation extends ChangeNotifier
    implements PixivLibraryMergeTaskObservation {
  String? _runningKind;
  MigrationProgress? _progress;

  @override
  String? get runningKind => _runningKind;

  @override
  MigrationProgress? get progress => _progress;

  void setRunning(String? kind, [MigrationProgress? progress]) {
    _runningKind = kind;
    _progress = progress;
    notifyListeners();
  }

  void setProgress(MigrationProgress progress) {
    _progress = progress;
    notifyListeners();
  }

  void clearTask() {
    _runningKind = null;
    _progress = null;
    notifyListeners();
  }
}

PixivMergeResidueEntry _residueEntry(
  MergeRetainedItem item, {
  String? path,
  bool exists = true,
  bool accessible = true,
  bool isDirectory = false,
  bool isLink = false,
  bool invalid = false,
  int? bytes = 1024,
  String? error,
}) {
  return PixivMergeResidueEntry(
    item: item,
    path: path ??
        (item.side == MergeSide.source ? item.sourcePath : item.targetPath),
    exists: exists,
    accessible: accessible,
    isDirectory: isDirectory,
    isLink: isLink,
    invalidReportPath: invalid,
    bytes: bytes,
    error: error,
  );
}

/// UI 测试的残留服务：不碰真实文件系统（testWidgets 的 fake-async 下真实
/// 异步 IO 不会自行完成），只返回与真实 `inspectReport/listDirectory/export`
/// 同类型的结果；真实服务由本文件里的非 widget `test` 用例另行覆盖。
class _FakeResidueService extends PixivLibraryMergeResidueService {
  _FakeResidueService({
    required this.entries,
    this.listings = const <String, PixivMergeResidueListing>{},
    this.exportResult,
  });

  List<PixivMergeResidueEntry> entries;
  final Map<String, PixivMergeResidueListing> listings;
  PixivMergeResidueExportResult? exportResult;
  final List<({String destination, Set<String>? keys})> exportCalls =
      <({String destination, Set<String>? keys})>[];

  @override
  Future<List<PixivMergeResidueEntry>> inspectReport(
    MergeReport report,
  ) async =>
      entries;

  @override
  Future<PixivMergeResidueEntry> inspectRetainedItem(
    MergeReport report,
    MergeRetainedItem item,
  ) async =>
      entries.firstWhere(
        (entry) => entry.item.retainedKey == item.retainedKey,
        orElse: () => entries.first,
      );

  @override
  Future<PixivMergeResidueListing> listDirectory({
    required MergeReport report,
    required MergeSide side,
    required String path,
  }) async =>
      listings[path] ??
      const PixivMergeResidueListing(error: '测试未配置该目录');

  @override
  Future<PixivMergeResidueExportResult> export({
    required MergeReport report,
    required String destinationDirectory,
    Set<String>? retainedKeys,
  }) async {
    exportCalls.add((
      destination: destinationDirectory,
      keys: retainedKeys == null ? null : Set<String>.from(retainedKeys),
    ));
    return exportResult ??
        PixivMergeResidueExportResult(
          success: true,
          sessionDirectory: '/virtual/export_session',
          destination: destinationDirectory,
          manifestPath: '/virtual/export_session/export_manifest.json',
          items: const <PixivMergeResidueExportItemResult>[],
        );
  }
}

const String _kMergeId = 'merge_ui_test_001';

// ---------------------------------------------------------------------------
// 夹具
// ---------------------------------------------------------------------------

MergeItemPlan _planItem(
  String id, {
  MergeItemState state = MergeItemState.move,
  String? title,
  String? sourcePath,
  String? targetPath,
  String reason = 'moved',
  String? failedReason,
  String? finalPath,
  String? stagingPath,
  String? handlingSteps,
  String? itemKey,
  String folder = 'root',
  String? targetFolderId = 'root',
}) {
  final src = sourcePath ?? '/fake/source/作品$id';
  return MergeItemPlan(
    itemKey: itemKey ?? '$folder|$id',
    workId: id,
    rowId: id,
    title: title ?? '作品$id',
    sourceFolderId: folder,
    sourceFolderName: folder,
    sourceName: p.basename(src),
    sourcePath: src,
    state: state,
    reason: reason,
    failedReason: failedReason,
    targetPath: targetPath,
    targetFolderId: targetFolderId,
    targetFolderName: targetFolderId,
    finalPath: finalPath,
    stagingPath: stagingPath,
    handlingSteps: handlingSteps,
  );
}

MergeRetainedItem _retainedItem(
  String key, {
  MergeSide side = MergeSide.source,
  MergeRetainedKind kind = MergeRetainedKind.duplicate,
  String reason = 'duplicateInTarget',
  String? title,
  String? workId,
  String? rowId,
  String? sourcePath,
  String? targetPath,
  String folder = 'root',
  String? folderId = 'root',
  String? itemKey,
  bool? exists = true,
  bool? accessible = true,
  bool? isDirectory = false,
  int? bytes = 1024,
  bool exportable = true,
}) {
  return MergeRetainedItem(
    retainedKey: key,
    side: side,
    kind: kind,
    status: 'retained',
    reason: reason,
    itemKey: itemKey,
    rowId: rowId ?? workId,
    workId: workId,
    title: title ?? (workId == null ? '保留项$key' : '作品$workId'),
    folderId: folderId,
    folder: folder,
    sourcePath: sourcePath ??
        (side == MergeSide.source ? '/fake/source/作品$key' : null),
    targetPath: targetPath ??
        (side == MergeSide.target ? '/fake/target/作品$key' : null),
    sourceExists: side == MergeSide.source ? exists : null,
    sourceAccessible: side == MergeSide.source ? accessible : null,
    targetExists: side == MergeSide.target ? exists : null,
    targetAccessible: side == MergeSide.target ? accessible : null,
    isDirectory: isDirectory,
    bytes: bytes,
    exportable: exportable && side == MergeSide.source,
  );
}

MergeReport _report({
  String mergeId = _kMergeId,
  String sourceRoot = '/fake/source',
  String targetRoot = '/fake/target',
  String? currentRoot,
  bool partial = false,
  MergePhase phase = MergePhase.completed,
  List<MergeItemPlan> items = const <MergeItemPlan>[],
  List<MergeRetainedItem> retained = const <MergeRetainedItem>[],
  MergeSummary? summary,
  List<MergeBlocker> blockers = const <MergeBlocker>[],
  List<String> errors = const <String>[],
  List<String> ownedResidualPaths = const <String>[],
  String? lastError,
  int updatedAt = 1764000000000,
  bool stopRequested = false,
}) {
  return MergeReport(
    mergeId: mergeId,
    generatedAt: updatedAt - 1000,
    updatedAt: updatedAt,
    partial: partial,
    phase: phase,
    sourceRoot: sourceRoot,
    targetRoot: targetRoot,
    currentRoot: currentRoot ??
        (phase == MergePhase.completed && !partial ? targetRoot : sourceRoot),
    appVersion: 'test-1.0',
    stopRequested: stopRequested,
    summary: summary ?? MergeSummary.fromItems(items),
    items: items,
    retainedItems: retained,
    retainedCounts: MergeRetainedCounts.fromItems(retained),
    blockers: blockers,
    errors: errors,
    ownedResidualPaths: ownedResidualPaths,
    lastError: lastError,
  );
}

PixivLibraryMergePreflight _preflight({
  String source = '/fake/source',
  String target = '/fake/target',
  List<MergeItemPlan> items = const <MergeItemPlan>[],
  List<MergeRetainedItem> retained = const <MergeRetainedItem>[],
  List<MergeBlocker> blockers = const <MergeBlocker>[],
  MergeSpaceEstimate? space,
  List<String> warnings = const <String>[],
  String fingerprint = 'fp-merge-ui-001',
  MergeSummary? summary,
}) {
  return PixivLibraryMergePreflight(
    plan: MergePlan(
      sourceRoot: source,
      targetRoot: target,
      sourceLibraryId: 'lib-source',
      targetLibraryId: 'lib-target',
      fingerprint: fingerprint,
      items: items,
      retainedItems: retained,
      retainedCounts: MergeRetainedCounts.fromItems(retained),
      summary: summary ?? MergeSummary.fromItems(items),
      blockers: blockers,
    ),
    space: space,
    warnings: warnings,
  );
}

MergeJournal _journal({
  String mergeId = _kMergeId,
  String sourceRoot = '/fake/source',
  String targetRoot = '/fake/target',
  MergePhase phase = MergePhase.items,
  bool targetWritesStarted = false,
  Map<String, Object?> ownedPaths = const <String, Object?>{},
  bool stopRequested = false,
}) {
  return MergeJournal(
    mergeId: mergeId,
    phase: phase,
    sourceRoot: sourceRoot,
    targetRoot: targetRoot,
    sourceLibraryId: 'lib-source',
    targetLibraryId: 'lib-target',
    targetWritesStarted: targetWritesStarted,
    ownedPaths: ownedPaths,
    stopRequested: stopRequested,
  );
}

MergeJournalStatus _journalStatus({
  String mergeId = _kMergeId,
  String sourceRoot = '/fake/source',
  String targetRoot = '/fake/target',
  MergePhase phase = MergePhase.items,
  bool targetWritesStarted = false,
}) {
  return MergeJournalStatus(
    state: MergeJournalReadState.valid,
    path: '/fake/data/pixiv_library_merge/journal.json',
    mergeId: mergeId,
    sourceRoot: sourceRoot,
    targetRoot: targetRoot,
    phase: phase,
    schemaVersion: kPixivLibraryMergeJournalSchemaVersion,
    targetWritesStarted: targetWritesStarted,
  );
}

PixivLibraryMergeUiDependencies _fakeDeps({
  required String source,
  String? dataPath,
  List<String> roots = const <String>[],
  PixivLibraryMergePreflightRunner? preflight,
  PixivLibraryMergeStartRunner? start,
  PixivLibraryMergeResumeRunner? resume,
  PixivLibraryMergeStopCall? stop,
  PixivLibraryMergeAbandonRunner? abandon,
  PixivLibraryMergeReportsReader? readReports,
  PixivLibraryMergeSingleReportReader? readReport,
  PixivLibraryMergeJournalStatusReader? readJournalStatus,
  PixivLibraryMergeJournalReader? readJournal,
  PixivLibraryMergeDirectoryPick? pickDirectory,
  PixivLibraryMergeDirectoryPick? pickExportDirectory,
  PixivLibraryMergeTaskObservation? observation,
  PixivLibraryMergeResidueService? residueService,
}) {
  return PixivLibraryMergeUiDependencies(
    options: dataPath == null ? null : PixivLibraryMergeOptions(dataPath: dataPath),
    preflight: preflight ??
        ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) =>
            Future<PixivLibraryMergePreflight>.error(
                StateError('未预期的 preflight：$from -> $to')),
    start: start ??
        ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) =>
            Future<PixivLibraryMergeResult>.error(StateError('未预期的 start')),
    resume: resume ??
        ({PixivLibraryMergeOptions? options}) =>
            Future<PixivLibraryMergeResult>.error(StateError('未预期的 resume')),
    stop: stop ?? ([String? mergeId]) async => false,
    abandon: abandon ?? ({PixivLibraryMergeOptions? options}) async => false,
    readReports: readReports ??
        ({PixivLibraryMergeOptions? options}) => const <MergeStoredReport>[],
    readReport: readReport ??
        (String mergeId, {PixivLibraryMergeOptions? options}) =>
            MergeStoredReport(
              state: MergeReportReadState.missing,
              mergeId: mergeId,
              path: '',
            ),
    readJournalStatus: readJournalStatus ??
        ({PixivLibraryMergeOptions? options}) => const MergeJournalStatus(
              state: MergeJournalReadState.missing,
              path: '',
            ),
    readJournal: readJournal ??
        ({PixivLibraryMergeOptions? options}) => const MergeJournalReadResult(
              state: MergeJournalReadState.missing,
              path: '',
            ),
    readSourceRoot: () => source,
    readRegisteredRoots: () => roots,
    pickDirectory: pickDirectory ??
        (BuildContext context, {String? initialPath}) async => null,
    pickExportDirectory: pickExportDirectory ??
        (BuildContext context, {String? initialPath}) async => null,
    taskObservation: observation,
    residueService: residueService,
  );
}

Widget _app(Widget home, {double textScale = 1.0}) {
  return MaterialApp(
    theme: ThemeData(useMaterial3: true),
    home: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: home,
      ),
    ),
  );
}

Future<void> _pump(
  WidgetTester tester,
  Widget home, {
  double textScale = 1.0,
  Size size = const Size(420, 900),
  bool settle = true,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_app(home, textScale: textScale));
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _tap(
  WidgetTester tester,
  Finder finder, {
  bool settle = true,
}) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }
}

class _RouteLauncher extends StatelessWidget {
  const _RouteLauncher({required this.builder});
  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Builder(
          builder: (context) => FilledButton(
            key: const ValueKey('test-open-merge-page'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: builder),
            ),
            child: const Text('打开测试页面'),
          ),
        ),
      ),
    );
  }
}

Future<void> _pumpOnRoute(
  WidgetTester tester,
  WidgetBuilder builder, {
  Size size = const Size(420, 900),
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_app(_RouteLauncher(builder: builder)));
  await tester.tap(find.byKey(const ValueKey('test-open-merge-page')));
  await tester.pumpAndSettle();
}

File _mergeJournalFile(String dataPath) =>
    File(p.join(dataPath, 'pixiv_library_merge', 'journal.json'));

/// 在 `testWidgets` 的 fake-async 体内不能 await 真实文件 IO；用同步写直接
/// 落到与 B 同一布局的 `reports/<mergeId>.json`（schema 与 D 的 toJson 一致）。
void _writeReportToStoreSync(String dataPath, MergeReport report) {
  final dir = Directory(p.join(dataPath, 'pixiv_library_merge', 'reports'))
    ..createSync(recursive: true);
  File(p.join(dir.path, '${report.mergeId}.json'))
      .writeAsStringSync(jsonEncode(report.toJson()), flush: true);
}

List<MethodCall> _mockClipboard(WidgetTester tester) {
  final calls = <MethodCall>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData' ||
          call.method == 'Clipboard.getData') {
        calls.add(call);
      }
      return null;
    },
  );
  addTearDown(() {
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });
  return calls;
}

/// 只读树指纹：用于断言拒绝/导出前后源、目标、外部目录字节不变。
Map<String, String> _treeFingerprint(Directory root) {
  final out = <String, String>{};
  for (final entity in root.listSync(recursive: true, followLinks: false)) {
    final relative = p.relative(entity.path, from: root.path);
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.file) {
      final bytes = File(entity.path).readAsBytesSync();
      out[relative] = 'f:${bytes.length}:${base64Encode(bytes)}';
    } else if (type == FileSystemEntityType.directory) {
      out[relative] = 'd';
    } else if (type == FileSystemEntityType.link) {
      out[relative] = 'l';
    } else {
      out[relative] = 'other:$type';
    }
  }
  return out;
}

/// 创建目录链接：优先 Link；Windows 无权限时退回 NTFS junction（mklink /J）。
Future<void> _createDirectoryLink(String linkPath, String targetPath) async {
  try {
    await Link(linkPath).create(targetPath);
    return;
  } catch (_) {
    if (!Platform.isWindows) rethrow;
  }
  final result = await Process.run(
    'cmd',
    <String>['/c', 'mklink', '/J', linkPath, targetPath],
  );
  if (result.exitCode != 0) {
    throw StateError('无法创建目录链接（测试夹具）：${result.stderr}');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late List<String> savedSettings;

  setUpAll(() async {
    if (Platform.isWindows) {
      sqlite_open.open.overrideFor(
        sqlite_open.OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
      );
    }
    savedPaths = PathProviderPlatform.instance;
    savedSettings = List<String>.from(appdata.settings);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workspace = await Directory.systemTemp.createTemp('pk126_merge_ui_');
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
      // Windows 上可能仍有 sqlite 句柄，留临时目录即可。
    }
  });

  setUp(() {
    MigrationTaskController.debugUiCoalesceMsOverride = 0;
    PixivLibraryMergeGate.installTestAllowGuard();
    HistoryWriteBarrier.instance.resetForTest();
    HistoryTargetAliasRegistry.instance.resetForTest();
    final mergeDir = Directory(p.join(App.dataPath, 'pixiv_library_merge'));
    if (mergeDir.existsSync()) mergeDir.deleteSync(recursive: true);
    final m2 = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    if (m2.existsSync()) m2.deleteSync();
  });

  tearDown(() {
    final current = MigrationTaskController.instance.current;
    if (current != null) {
      try {
        current.finish(completed: false);
      } catch (_) {}
    }
    HistoryWriteBarrier.instance.resetForTest();
    HistoryTargetAliasRegistry.instance.resetForTest();
    PixivLibraryMergeGate.installTestAllowGuard();
    final mergeDir = Directory(p.join(App.dataPath, 'pixiv_library_merge'));
    if (mergeDir.existsSync()) mergeDir.deleteSync(recursive: true);
    final m2 = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    if (m2.existsSync()) m2.deleteSync();
  });

  group('G1 设置入口常驻/待恢复/M2 文案', () {
    testWidgets('设置 tile：新增合并/报告入口与旧入口并列；pending journal 显示继续未完成',
        (tester) async {
      final caseDir = Directory(p.join(workspace.path, 'settings_tile'))
        ..createSync(recursive: true);
      final source = Directory(p.join(caseDir.path, '源库'))..createSync();
      final old = appdata.settings[pixivDownloadDirSettingIndex];
      addTearDown(() {
        appdata.settings[pixivDownloadDirSettingIndex] = old;
      });
      appdata.settings[pixivDownloadDirSettingIndex] = source.path;

      Widget hostTile({String key = 'a'}) => MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: PixivDownloadDirTile(
                  key: ValueKey(key),
                  rescanLocalComics: (_) async {},
                ),
              ),
            ),
          );

      await tester.pumpWidget(hostTile());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final root = effectivePixivDownloadRoot();
      expect(root, source.path);
      expect(find.text('Pixiv 专属下载目录'), findsOneWidget);
      expect(find.text('合并到已有 Pixiv 库…'), findsOneWidget);
      expect(find.textContaining('重复与冲突留在源位置'), findsOneWidget);
      expect(find.textContaining('源：${source.path}'), findsOneWidget);
      expect(find.text('查看 Pixiv 库合并报告'), findsOneWidget);
      expect(find.text('继续未完成的 Pixiv 库合并'), findsNothing);
      // 旧 M1/M2 入口在各自条件不满足时保持不显示（没有被新入口顶替或改名）。
      expect(find.text('把旧的 Pixiv 下载搬过来'), findsNothing);
      expect(find.text('下载根迁移未完成'), findsNothing);

      // 入口可点：打开合并页（隔离的 App.dataPath 下没 journal → 预检选择态）。
      await _tap(tester, find.byKey(const ValueKey('pixiv-library-merge-entry')),
          settle: false);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(PixivLibraryMergePage), findsOneWidget);
      expect(find.textContaining('当前 Pixiv 下载根（源根，只读）'), findsOneWidget);
      await tester.pageBack();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(PixivDownloadDirTile), findsOneWidget);

      // pending journal（这里只需存在性）→ 继续入口独立出现，报告入口仍在。
      final journal = _mergeJournalFile(App.dataPath);
      journal.parent.createSync(recursive: true);
      journal.writeAsStringSync('{"mergeId":"pending-ui"}');
      await tester.pumpWidget(hostTile(key: 'b'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('继续未完成的 Pixiv 库合并'), findsOneWidget);
      expect(find.text('查看 Pixiv 库合并报告'), findsOneWidget);
      expect(find.text('合并到已有 Pixiv 库…'), findsOneWidget);
    });

    testWidgets('M2 对话框：无 journal 的预检失败不显示保留文案；有 journal 的失败仍显示可重试/继续',
        (tester) async {
      final m2 = File(p.join(App.dataPath, 'pixiv_root_move.json'));
      Future<void> pumpDialog() async {
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: PixivRootMoveDialog(
              key: UniqueKey(),
              from: p.join(workspace.path, 'm2-from'),
              to: p.join(workspace.path, 'm2-to'),
              runner: ({
                String? from,
                String? to,
                bool resume = false,
                void Function(String stage)? afterStage,
              }) async {
                throw StateError('预检失败：目标目录非空，测试拒绝');
              },
            ),
          ),
        ));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(m2.existsSync(), isFalse);
      await pumpDialog();
      expect(find.textContaining('预检失败：目标目录非空，测试拒绝'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('关闭'), findsOneWidget);
      expect(find.text('迁移日志与两边资料都已保留，可稍后重试或继续。'), findsNothing);
      expect(find.textContaining('两边资料都已保留'), findsNothing);

      m2.parent.createSync(recursive: true);
      m2.writeAsStringSync(jsonEncode(<String, dynamic>{
        'from': p.join(workspace.path, 'm2-from'),
        'to': p.join(workspace.path, 'm2-to'),
        'temporary': '${p.join(workspace.path, 'm2-to')}.pixiv_pending_test',
        'stage': 'copy',
        'libraryId': 'test-lib',
      }));
      await pumpDialog();
      expect(find.textContaining('预检失败：目标目录非空，测试拒绝'), findsOneWidget);
      expect(find.text('迁移日志与两边资料都已保留，可稍后重试或继续。'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('关闭'), findsOneWidget);
      m2.deleteSync();
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('startupHome：锁/引导优先；仅 main 且启动门有 pending 时包恢复 Host',
        (tester) async {
      final dataDir = Directory(p.join(workspace.path, 'startup_gate'))
        ..createSync(recursive: true);
      final store = MergeJournalStore.forDataPath(dataDir.path);

      // 无 journal：gate 安装为 missing，startupHome 仍返回原 MainPage。
      final emptyDir = Directory(p.join(workspace.path, 'startup_gate_empty'))
        ..createSync(recursive: true);
      await PixivLibraryMergeGate.installAtStartup(dataPath: emptyDir.path);

      final oldLock = appdata.settings[kStartupAppLockSettingIndex];
      final oldOnboarding = appdata.settings[kOnboardingCompletedSettingIndex];
      addTearDown(() {
        appdata.settings[kStartupAppLockSettingIndex] = oldLock;
        appdata.settings[kOnboardingCompletedSettingIndex] = oldOnboarding;
        PixivLibraryMergeGate.resetForTest(restoreAllowGuard: true);
      });
      appdata.settings[kStartupAppLockSettingIndex] = '0';
      appdata.settings[kOnboardingCompletedSettingIndex] = '1';
      expect(startupHome(), isA<MainPage>());
      expect(startupHome(), isNot(isA<PixivLibraryMergeRecoveryHost>()));

      final journalFile = File(store.journalPath);
      journalFile.parent.createSync(recursive: true);
      journalFile.writeAsStringSync(jsonEncode(_journal(
        mergeId: 'merge-startup-001',
        sourceRoot: p.join(dataDir.path, 'src'),
        targetRoot: p.join(dataDir.path, 'dst'),
        phase: MergePhase.items,
      ).toJson()));
      await PixivLibraryMergeGate.installAtStartup(dataPath: dataDir.path);
      expect(PixivLibraryMergeGate.instance.startupPending, isTrue);

      // 应用锁未满足 / 未完成引导：Host 不能抢在前面。
      appdata.settings[kStartupAppLockSettingIndex] = '1';
      appdata.settings[kOnboardingCompletedSettingIndex] = '0';
      expect(startupHome(), isA<AuthPage>());
      expect(startupHome(appLockSatisfied: true), isA<OnboardingPage>());
      // 引导已完成但锁未满足 → Auth 仍优先。
      appdata.settings[kOnboardingCompletedSettingIndex] = '1';
      expect(startupHome(), isA<AuthPage>());
      // 锁通过且引导完成后才是恢复 Host（不是裸 MainPage）。
      appdata.settings[kStartupAppLockSettingIndex] = '0';
      appdata.settings[kOnboardingCompletedSettingIndex] = '1';
      expect(startupHome(), isA<PixivLibraryMergeRecoveryHost>());
      expect(startupHome(appLockSatisfied: true),
          isA<PixivLibraryMergeRecoveryHost>());
    });
  });

  group('G2 恢复 Host', () {
    testWidgets('可解析 pending：显示恢复提示与三按钮，稍后处理收起，不自动 resume',
        (tester) async {
      final obs = _FakeTaskObservation();
      var resumeCalls = 0;
      final report = _report(
        mergeId: 'merge-host-001',
        partial: true,
        phase: MergePhase.items,
        items: <MergeItemPlan>[
          _planItem('pixiv1', state: MergeItemState.success),
        ],
      );
      final deps = _fakeDeps(
        source: '/fake/source',
        observation: obs,
        readJournalStatus: ({options}) => _journalStatus(
          mergeId: 'merge-host-001',
          phase: MergePhase.items,
        ),
        readJournal: ({options}) => MergeJournalReadResult(
          state: MergeJournalReadState.valid,
          path: '/fake/data/pixiv_library_merge/journal.json',
          journal: _journal(mergeId: 'merge-host-001', phase: MergePhase.items),
        ),
        resume: ({options}) async {
          resumeCalls++;
          return const PixivLibraryMergeResult(noop: true);
        },
        readReports: ({options}) => <MergeStoredReport>[
          MergeStoredReport(
            state: MergeReportReadState.valid,
            mergeId: 'merge-host-001',
            path: '/fake/report.json',
            report: report,
          ),
        ],
      );

      await _pump(
        tester,
        PixivLibraryMergeRecoveryHost(
          dependencies: deps,
          child: const Center(child: Text('HOME-CHILD')),
        ),
      );

      expect(find.text('HOME-CHILD'), findsOneWidget);
      expect(find.text('Pixiv 库合并未完成'), findsOneWidget);
      expect(find.textContaining('源/目标根写与扫描已冻结以保护数据'), findsOneWidget);
      expect(find.textContaining('不会自动继续'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-recovery-resume')), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-recovery-report')), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-recovery-later')), findsOneWidget);
      expect(resumeCalls, 0, reason: '启动 Host 只提示，绝不自动 resume');

      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-recovery-later')));
      expect(find.byKey(const ValueKey('pixiv-merge-recovery-banner')), findsNothing);
      expect(find.text('HOME-CHILD'), findsOneWidget);
      expect(resumeCalls, 0);

      // 重新重建 Host 仍会提示（稍后处理只是本次隐藏）——从设置入口仍可进入。
      await tester.pumpWidget(_app(PixivLibraryMergeRecoveryHost(
        key: UniqueKey(),
        dependencies: deps,
        child: const Center(child: Text('HOME-CHILD')),
      )));
      await tester.pumpAndSettle();
      expect(find.text('Pixiv 库合并未完成'), findsOneWidget);

      // 查看报告可达：Host 带上 status.mergeId → 直接打开这份报告的详情。
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-recovery-report')));
      expect(find.byType(PixivLibraryMergeReportDetailPage), findsOneWidget);
      expect(find.textContaining('merge-host-001'), findsWidgets);
      expect(find.textContaining('部分完成，可继续合并'), findsWidgets);
      await tester.pageBack();
      await tester.pumpAndSettle();
      // 报告详情由列表页自动打开：先回到列表，再回 Host。
      expect(find.byType(PixivLibraryMergeReportPage), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Pixiv 库合并未完成'), findsOneWidget);
      expect(resumeCalls, 0);
    });

    testWidgets('损坏 journal：只提示保留/诊断，不删除、不提供继续或自动恢复',
        (tester) async {
      final dataDir = Directory(p.join(workspace.path, 'host_corrupt'))
        ..createSync(recursive: true);
      final store = MergeJournalStore.forDataPath(dataDir.path);
      final journal = store.journalPath;
      Directory(p.dirname(journal)).createSync(recursive: true);
      File(journal).writeAsStringSync('{ this is not valid json');

      final deps = PixivLibraryMergeUiDependencies(
        options: PixivLibraryMergeOptions(dataPath: dataDir.path),
        readSourceRoot: () => '/fake/source',
        readRegisteredRoots: () => const <String>[],
      );
      await _pump(
        tester,
        PixivLibraryMergeRecoveryHost(
          dependencies: deps,
          child: const Center(child: Text('HOME-CHILD')),
        ),
      );
      expect(find.textContaining('Pixiv 库合并状态损坏'), findsWidgets);
      expect(find.textContaining('不会删除 journal'), findsOneWidget);
      expect(find.textContaining(journal), findsWidgets);
      expect(find.byKey(const ValueKey('pixiv-merge-recovery-report')), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-recovery-later')), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-recovery-resume')), findsNothing);
      expect(find.text('继续合并'), findsNothing);
      expect(File(journal).existsSync(), isTrue,
          reason: '损坏 journal 只能诊断/保留，不能删除');
      expect(File(journal).readAsStringSync(), contains('not valid json'));
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-recovery-later')));
      expect(find.byKey(const ValueKey('pixiv-merge-recovery-banner')), findsNothing);
      expect(File(journal).existsSync(), isTrue);
    });

    testWidgets('Host 的「继续合并」是显式动作：打开合并页并调用 resume 一次',
        (tester) async {
      final obs = _FakeTaskObservation();
      var resumeCalls = 0;
      final completer = Completer<PixivLibraryMergeResult>();
      final report = _report(partial: true, phase: MergePhase.items);
      final deps = _fakeDeps(
        source: '/fake/source',
        observation: obs,
        readJournalStatus: ({options}) =>
            _journalStatus(phase: MergePhase.items),
        readJournal: ({options}) => MergeJournalReadResult(
          state: MergeJournalReadState.valid,
          path: '/fake/data/pixiv_library_merge/journal.json',
          journal: _journal(phase: MergePhase.items),
        ),
        resume: ({options}) {
          resumeCalls++;
          return completer.future;
        },
        readReport: (mergeId, {options}) => MergeStoredReport(
          state: MergeReportReadState.valid,
          mergeId: mergeId,
          path: '/fake/report.json',
          report: report,
        ),
      );
      await _pump(
        tester,
        PixivLibraryMergeRecoveryHost(
          dependencies: deps,
          child: const Center(child: Text('HOME-CHILD')),
        ),
      );
      expect(resumeCalls, 0);
      await tester.ensureVisible(
          find.byKey(const ValueKey('pixiv-merge-recovery-resume')));
      await tester.tap(find.byKey(const ValueKey('pixiv-merge-recovery-resume')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(PixivLibraryMergePage), findsOneWidget);
      expect(resumeCalls, 1, reason: '只有用户点「继续合并」才显式 resume');
      // 收尾：让假的 resume future 结束，避免遗留 pending。
      obs.clearTask();
      completer.complete(PixivLibraryMergeResult(
        mergeId: _kMergeId,
        stopped: true,
        partial: true,
        report: report,
      ));
      await tester.pumpAndSettle();
    });
  });

  group('G3 合并页：目标选择、只读预检、确认与进度', () {
    testWidgets('选目标→只读预检：计数/相关任务/阻塞/空间可见，阻塞时开始禁用且不写盘',
        (tester) async {
      final caseDir = Directory(p.join(workspace.path, 'g3_preflight'))
        ..createSync(recursive: true);
      final srcDir = Directory(p.join(caseDir.path, 'src'))..createSync();
      final tgtDir = Directory(p.join(caseDir.path, 'tgt'))..createSync();
      final sentinel = File(p.join(tgtDir.path, '既有作品.txt'))
        ..writeAsStringSync('keep-me');
      final otherDir = Directory(p.join(caseDir.path, 'other'))..createSync();
      final before = tgtDir
          .listSync(followLinks: false)
          .map((e) => p.basename(e.path))
          .toList()
        ..sort();

      final preflightCalls = <(String, String)>[];
      var startCalls = 0;
      final pre = _preflight(
        source: srcDir.path,
        target: tgtDir.path,
        items: <MergeItemPlan>[
          _planItem('pixiv100', title: '作品甲',
              sourcePath: p.join(srcDir.path, '作品甲')),
          _planItem('pixiv101',
              state: MergeItemState.duplicate,
              title: '重复作品',
              reason: 'duplicateInTarget',
              sourcePath: p.join(srcDir.path, '重复作品')),
          _planItem('pixiv102',
              state: MergeItemState.conflict,
              title: '冲突作品',
              reason: 'targetSameIdDifferentContent',
              sourcePath: p.join(srcDir.path, '冲突作品')),
          _planItem('pixiv103',
              state: MergeItemState.unprocessed,
              title: '未处理作品',
              reason: 'unprocessed',
              sourcePath: p.join(srcDir.path, '未处理作品')),
        ],
        retained: <MergeRetainedItem>[
          _retainedItem('g3-retained', title: '源保留甲',
              sourcePath: p.join(srcDir.path, '保留甲')),
        ],
        blockers: const <MergeBlocker>[
          MergeBlocker(
            code: 'relatedDownloadTasks',
            message:
                '存在与本次合并相关的未完成下载任务（2 个）：作品A（active）、作品B（paused）',
            detail: '作品A（active）\n作品B（paused）',
          ),
        ],
        space: const MergeSpaceEstimate(
          requiredBytes: 100000,
          availableBytes: 200000,
          sufficient: true,
          unknown: false,
        ),
        warnings: const <String>['可用空间估算来自只读检查，请自行确认'],
      );
      final obs = _FakeTaskObservation();
      final deps = _fakeDeps(
        source: srcDir.path,
        roots: <String>[srcDir.path, tgtDir.path, otherDir.path],
        observation: obs,
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async {
          preflightCalls.add((from, to));
          return pre;
        },
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) async {
          startCalls++;
          return const PixivLibraryMergeResult(success: true);
        },
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));

      expect(find.textContaining(srcDir.path), findsWidgets);
      expect(find.textContaining('预检只读：不建目录、不写 journal'), findsOneWidget);
      // 已登记库快捷项排除源根。
      expect(find.byKey(const ValueKey('pixiv-merge-quick-root-0')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-quick-root-1')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-quick-root-2')),
          findsNothing);
      final tile0 = tester.widget<ListTile>(
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      expect((tile0.title as Text).data, tgtDir.path);
      expect(preflightCalls, isEmpty,
          reason: '打开页面只读源根，不自动预检、不自动启动');

      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      expect(preflightCalls.length, 1);
      expect(preflightCalls.single.$1, srcDir.path);
      expect(preflightCalls.single.$2, tgtDir.path);
      expect(startCalls, 0);

      expect(find.text('只读预检结果'), findsOneWidget);
      expect(find.text('可迁移/成功 1'), findsOneWidget);
      expect(find.text('重复 1'), findsOneWidget);
      expect(find.text('冲突 1'), findsOneWidget);
      expect(find.text('未处理 1'), findsOneWidget);
      expect(find.text('失败 0'), findsOneWidget);
      expect(find.textContaining('需写入约'), findsOneWidget);
      expect(find.textContaining('目标卷可用 195.3 KiB'), findsOneWidget);
      expect(find.textContaining('（足够）'), findsOneWidget);
      expect(find.textContaining('提醒：可用空间估算来自只读检查'), findsOneWidget);
      expect(find.textContaining('存在与本次合并相关的未完成下载任务（2 个）'),
          findsOneWidget);
      expect(find.textContaining('作品A（active）'), findsWidgets);
      expect(find.textContaining('作品B（paused）'), findsWidgets);
      expect(
          find.textContaining('相关未完成任务：本流程不会自动暂停、取消或改写任务或队列'),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-blockers')),
          findsOneWidget);

      final startButton = tester
          .widget<FilledButton>(find.byKey(const ValueKey('pixiv-merge-start')));
      expect(startButton.onPressed, isNull,
          reason: '有阻塞项时开始按钮必须禁用');
      expect(startCalls, 0);

      // 预检清单可展开（只读）。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-preflight-items')));
      expect(find.textContaining('重复作品 · 重复'), findsOneWidget);
      expect(find.textContaining('冲突作品 · 冲突'), findsOneWidget);
      expect(find.textContaining('源：${p.join(srcDir.path, '重复作品')}'),
          findsOneWidget);

      // 预检零写盘：目标目录内容/哨兵文件未变；没有开始 → start 未调用。
      final after = tgtDir
          .listSync(followLinks: false)
          .map((e) => p.basename(e.path))
          .toList()
        ..sort();
      expect(after, before);
      expect(sentinel.readAsStringSync(), 'keep-me');
      expect(startCalls, 0);
      expect(obs.runningKind, isNull);
    });

    testWidgets('选择其他目录：取消/选择器异常/预检异常都有可读状态，不崩溃',
        (tester) async {
      var pickerMode = 'cancel';
      var preflightCalls = 0;
      var failPreflight = false;
      final deps = _fakeDeps(
        source: '/virtual/源根',
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async {
          preflightCalls++;
          if (failPreflight) {
            throw StateError('预检不合法：目标在源根内，拒绝');
          }
          return _preflight(source: from, target: to, items: [
            _planItem('pixiv1', sourcePath: '/virtual/源根/作品1'),
          ]);
        },
        pickDirectory: (BuildContext context, {String? initialPath}) async {
          if (pickerMode == 'throw') throw StateError('目录选择器不可用');
          if (pickerMode == 'cancel') return null;
          return '/virtual/另一个库';
        },
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      expect(find.textContaining('/virtual/源根'), findsWidgets);

      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-choose-target')));
      expect(find.text('已取消选择目标目录'), findsOneWidget);
      expect(preflightCalls, 0);

      pickerMode = 'throw';
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-choose-target')));
      expect(find.textContaining('选择目录失败：'), findsOneWidget);
      expect(find.textContaining('目录选择器不可用'), findsOneWidget);
      expect(preflightCalls, 0);

      pickerMode = 'path';
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-choose-target')));
      expect(preflightCalls, 1);
      expect(find.textContaining('已选目标：/virtual/另一个库'), findsOneWidget);
      expect(find.text('只读预检结果'), findsOneWidget);

      failPreflight = true;
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-repreflight')));
      expect(find.textContaining('预检失败 / 不合法'), findsOneWidget);
      expect(find.textContaining('预检不合法：目标在源根内，拒绝'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-start')), findsNothing,
          reason: '预检失败不能出现可开始的按钮');
      expect(tester.takeException(), isNull);
    });

    testWidgets('确认对话框关键语义；取消不启动；确认传指纹并显示真实进度（无虚假初始百分比）',
        (tester) async {
      final obs = _FakeTaskObservation();
      final startCompleter = Completer<PixivLibraryMergeResult>();
      var startCalls = 0;
      String? gotFrom;
      String? gotTo;
      String? gotFingerprint;
      final pre = _preflight(
        source: '/virtual/源根',
        target: '/virtual/目标库',
        fingerprint: 'fp-ui-777',
        items: <MergeItemPlan>[
          _planItem('pixiv1', sourcePath: '/virtual/源根/作品1'),
          _planItem('pixiv2', sourcePath: '/virtual/源根/作品2', title: '作品B'),
          _planItem('pixiv3', sourcePath: '/virtual/源根/作品3'),
        ],
      );
      final deps = _fakeDeps(
        source: '/virtual/源根',
        roots: <String>['/virtual/源根', '/virtual/目标库'],
        observation: obs,
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async =>
            pre,
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) {
          startCalls++;
          gotFrom = from;
          gotTo = to;
          gotFingerprint = expectedFingerprint;
          obs.setRunning(
            kPixivLibraryMergeTaskKind,
            const MigrationProgress(
              stage: 'items',
              completed: 1,
              total: 3,
              currentEntry: '作品B',
              processedBytes: 512,
              totalBytes: 4096,
            ),
          );
          return startCompleter.future;
        },
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      expect(find.text('开始合并'), findsOneWidget);
      final startButton = tester
          .widget<FilledButton>(find.byKey(const ValueKey('pixiv-merge-start')));
      expect(startButton.onPressed, isNotNull);

      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      expect(find.byKey(const ValueKey('pixiv-merge-confirm-dialog')),
          findsOneWidget);
      for (final phrase in <String>[
        '将移动不重复项到目标；重复/冲突留源原路径。',
        '不重复的完整作品会从源根移动到目标库',
        '完成后当前 Pixiv 下载根切换为目标库。',
        '此操作不可自动回滚已成功项',
        '返回页面不会停止合并',
        '不再在应用中展示',
      ]) {
        expect(find.textContaining(phrase), findsWidgets,
            reason: '确认对话框必须包含：$phrase');
      }
      expect(startCalls, 0);
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-confirm-cancel')));
      expect(find.byKey(const ValueKey('pixiv-merge-confirm-dialog')),
          findsNothing);
      expect(startCalls, 0, reason: '取消确认不得启动');

      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-confirm-start')),
          settle: false);
      await tester.pump(const Duration(milliseconds: 50));
      expect(startCalls, 1);
      expect(gotFrom, pre.plan.sourceRoot);
      expect(gotTo, pre.plan.targetRoot);
      expect(gotFingerprint, pre.fingerprint);

      expect(find.text('正在合并（后台运行）'), findsOneWidget);
      expect(find.text('阶段：迁移作品（复制校验 → 登记 → 清理源）'),
          findsOneWidget);
      expect(find.text('已完成 1/3 项'), findsOneWidget);
      expect(find.text('当前作品：作品B'), findsOneWidget);
      expect(find.textContaining('已处理 512 B / 4.0 KiB'), findsOneWidget);
      expect(find.textContaining('%'), findsNothing,
          reason: '页面不显示虚假的初始百分比');
      expect(find.text('停止合并'), findsOneWidget);
      expect(find.textContaining('当前作品完成后停止；不会自动回滚已成功项'), findsWidgets);
      final bars = tester
          .widgetList<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator))
          .toList();
      expect(bars.length, 1);
      expect(bars.single.value, closeTo(1 / 3, 0.0001));

      // 收尾：让假任务完成（成功），页面应转到终态，不遗留 pending。
      final report = _report(
        mergeId: _kMergeId,
        sourceRoot: '/virtual/源根',
        targetRoot: '/virtual/目标库',
        items: <MergeItemPlan>[
          _planItem('pixiv1',
              state: MergeItemState.success,
              sourcePath: '/virtual/源根/作品1'),
          _planItem('pixiv2',
              state: MergeItemState.success,
              sourcePath: '/virtual/源根/作品2'),
          _planItem('pixiv3',
              state: MergeItemState.success,
              sourcePath: '/virtual/源根/作品3'),
        ],
      );
      startCompleter.complete(PixivLibraryMergeResult(
        mergeId: _kMergeId,
        success: true,
        report: report,
      ));
      await tester.pump();
      obs.clearTask();
      await tester.pumpAndSettle();
      expect(find.text('合并成功'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('运行中返回只确认「返回后台继续」：不停止、不取消；重进绑定同一观察源',
        (tester) async {
      final obs = _FakeTaskObservation();
      var startCalls = 0;
      var stopCalls = 0;
      final startCompleter = Completer<PixivLibraryMergeResult>();
      final report = _report(
        mergeId: _kMergeId,
        partial: true,
        phase: MergePhase.items,
        items: <MergeItemPlan>[
          _planItem('pixiv1', state: MergeItemState.success),
        ],
      );
      final deps = _fakeDeps(
        source: '/virtual/源根',
        roots: <String>['/virtual/目标库'],
        observation: obs,
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async =>
            _preflight(
                source: '/virtual/源根',
                target: '/virtual/目标库',
                items: <MergeItemPlan>[
                  _planItem('pixiv1', sourcePath: '/virtual/源根/作品1'),
                ]),
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) {
          startCalls++;
          return startCompleter.future;
        },
        stop: ([String? mergeId]) async {
          stopCalls++;
          return true;
        },
      );
      await _pumpOnRoute(
          tester, (_) => PixivLibraryMergePage(dependencies: deps));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-confirm-start')),
          settle: false);
      obs.setRunning(
        kPixivLibraryMergeTaskKind,
        const MigrationProgress(
          stage: 'items',
          completed: 2,
          total: 5,
          currentEntry: '作品C',
          processedBytes: 2048,
          totalBytes: 8192,
        ),
      );
      await tester.pump();
      expect(find.text('已完成 2/5 项'), findsOneWidget);
      expect(find.text('当前作品：作品C'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pixiv-merge-back-dialog')),
          findsOneWidget);
      expect(find.text('返回后台继续'), findsOneWidget);
      expect(find.textContaining('停止并保留进度'), findsNothing);
      expect(stopCalls, 0);
      expect(startCalls, 1);
      expect(startCompleter.isCompleted, isFalse,
          reason: '返回不得取消任务或让其提前结束');

      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-back-stay')));
      expect(find.byKey(const ValueKey('pixiv-merge-back-dialog')),
          findsNothing);
      expect(find.byType(PixivLibraryMergePage), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-back-confirm')));
      expect(find.byType(PixivLibraryMergePage), findsNothing);
      expect(find.byKey(const ValueKey('test-open-merge-page')),
          findsOneWidget);
      expect(stopCalls, 0);
      expect(startCalls, 1);
      expect(startCompleter.isCompleted, isFalse);

      // 重进：同一个观察源（真实场景即同一 MigrationTaskController）。
      obs.setProgress(const MigrationProgress(
        stage: 'items',
        completed: 3,
        total: 5,
        currentEntry: '重进后作品',
        processedBytes: 4096,
        totalBytes: 8192,
      ));
      await tester.tap(find.byKey(const ValueKey('test-open-merge-page')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(PixivLibraryMergePage), findsOneWidget);
      expect(find.text('正在合并（后台运行）'), findsOneWidget);
      expect(find.text('已完成 3/5 项'), findsOneWidget);
      expect(find.text('当前作品：重进后作品'), findsOneWidget);
      expect(startCalls, 1, reason: '重进只观察，不重新启动任务');
      expect(stopCalls, 0);

      // 收尾：页 A 已 dispose，不消费 result；任务结束后不报错。
      obs.clearTask();
      startCompleter.complete(PixivLibraryMergeResult(
        mergeId: _kMergeId,
        success: true,
        report: report,
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('显式停止：传 mergeId；不自动继续；停止态显示继续/报告/残留入口且当前根仍源根',
        (tester) async {
      final obs = _FakeTaskObservation();
      var journalValid = false;
      var stopCalls = 0;
      var resumeCalls = 0;
      final stopIds = <String?>[];
      final startCompleter = Completer<PixivLibraryMergeResult>();
      MergeReport currentReport = _report(
        mergeId: _kMergeId,
        sourceRoot: '/virtual/源根',
        targetRoot: '/virtual/目标库',
        currentRoot: '/virtual/源根',
        partial: true,
        phase: MergePhase.stopped,
        stopRequested: true,
        items: <MergeItemPlan>[
          _planItem('pixiv1',
              state: MergeItemState.success,
              sourcePath: '/virtual/源根/作品1'),
          _planItem('pixiv2',
              state: MergeItemState.unprocessed,
              title: '未开始作品',
              reason: 'stoppedByUser',
              sourcePath: '/virtual/源根/作品2'),
        ],
        retained: <MergeRetainedItem>[
          _retainedItem('g3-stopped-retained',
              kind: MergeRetainedKind.unprocessed,
              reason: 'stoppedByUser',
              title: '未开始作品',
              sourcePath: '/virtual/源根/作品2'),
        ],
      );
      final successReport = _report(
        mergeId: _kMergeId,
        sourceRoot: '/virtual/源根',
        targetRoot: '/virtual/目标库',
        items: <MergeItemPlan>[
          _planItem('pixiv1',
              state: MergeItemState.success,
              sourcePath: '/virtual/源根/作品1'),
          _planItem('pixiv2',
              state: MergeItemState.success,
              sourcePath: '/virtual/源根/作品2'),
        ],
      );
      final deps = _fakeDeps(
        source: '/virtual/源根',
        roots: <String>['/virtual/目标库'],
        observation: obs,
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async =>
            _preflight(
                source: '/virtual/源根',
                target: '/virtual/目标库',
                items: <MergeItemPlan>[
                  _planItem('pixiv1', sourcePath: '/virtual/源根/作品1'),
                  _planItem('pixiv2',
                      sourcePath: '/virtual/源根/作品2', title: '未开始作品'),
                ]),
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) {
          journalValid = true;
          obs.setRunning(
            kPixivLibraryMergeTaskKind,
            const MigrationProgress(
              stage: 'items',
              completed: 1,
              total: 2,
              currentEntry: '作品2',
              processedBytes: 10,
              totalBytes: 20,
            ),
          );
          return startCompleter.future;
        },
        readJournalStatus: ({options}) => journalValid
            ? _journalStatus(
                mergeId: _kMergeId,
                sourceRoot: '/virtual/源根',
                targetRoot: '/virtual/目标库',
                phase: currentReport.phase,
                targetWritesStarted: true,
              )
            : const MergeJournalStatus(
                state: MergeJournalReadState.missing, path: ''),
        readJournal: ({options}) => journalValid
            ? MergeJournalReadResult(
                state: MergeJournalReadState.valid,
                path: '/fake/data/pixiv_library_merge/journal.json',
                journal: _journal(
                  mergeId: _kMergeId,
                  sourceRoot: '/virtual/源根',
                  targetRoot: '/virtual/目标库',
                  phase: currentReport.phase,
                  targetWritesStarted: true,
                  stopRequested: currentReport.stopRequested,
                ),
              )
            : const MergeJournalReadResult(
                state: MergeJournalReadState.missing, path: ''),
        readReports: ({options}) => <MergeStoredReport>[
          MergeStoredReport(
            state: MergeReportReadState.valid,
            mergeId: _kMergeId,
            path: '/fake/report.json',
            report: currentReport,
          ),
        ],
        stop: ([String? mergeId]) async {
          stopCalls++;
          stopIds.add(mergeId);
          return true;
        },
        resume: ({options}) async {
          resumeCalls++;
          journalValid = false;
          currentReport = successReport;
          return PixivLibraryMergeResult(
            mergeId: _kMergeId,
            success: true,
            report: successReport,
          );
        },
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-confirm-start')),
          settle: false);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('正在合并（后台运行）'), findsOneWidget);
      expect(find.text('停止合并'), findsOneWidget);

      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-stop')),
          settle: false);
      await tester.pump(const Duration(milliseconds: 50));
      expect(stopCalls, 1);
      expect(stopIds.single, _kMergeId,
          reason: '运行中应传入当前 journal 的 mergeId');
      expect(find.textContaining('已请求停止：当前作品完成后停止'), findsOneWidget);
      expect(find.textContaining('不会自动回滚已成功项'), findsWidgets);
      expect(find.textContaining('停止后不自动继续'), findsWidgets);
      expect(find.text('正在合并（后台运行）'), findsOneWidget,
          reason: '请求停止不会立即打断当前作品');

      // 当前作品完成边界后任务结束（stopped / partial，journal 保留）。
      journalValid = true;
      obs.clearTask();
      startCompleter.complete(PixivLibraryMergeResult(
        mergeId: _kMergeId,
        stopped: true,
        partial: true,
        report: currentReport,
      ));
      await tester.pumpAndSettle();

      expect(find.text('未完成的 Pixiv 库合并（不会自动继续）'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-resume')), findsOneWidget);
      expect(find.textContaining('已停止'), findsWidgets);
      expect(find.textContaining('当前下载根：/virtual/源根'), findsOneWidget);
      expect(find.text('未处理 1'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-view-report')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-view-residue')),
          findsOneWidget);
      expect(find.textContaining('不会自动回滚'), findsWidgets);
      expect(resumeCalls, 0, reason: '停止后不得自动继续');
      expect(find.text('回滚'), findsNothing);
      expect(find.textContaining('自动回滚按钮'), findsNothing);

      // 显式继续才 resume 一次，成功报告恢复终态。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-resume')));
      expect(resumeCalls, 1);
      await tester.pumpAndSettle();
      expect(find.text('合并成功'), findsOneWidget);
      expect(find.textContaining('当前下载根：/virtual/目标库'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('停止请求被拒（已进入历史/切根收尾）：给可读提示且保持运行态', (tester) async {
      final obs = _FakeTaskObservation();
      final completer = Completer<PixivLibraryMergeResult>();
      final deps = _fakeDeps(
        source: '/virtual/源根',
        roots: <String>['/virtual/目标库'],
        observation: obs,
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async =>
            _preflight(
                source: '/virtual/源根',
                target: '/virtual/目标库',
                items: <MergeItemPlan>[
                  _planItem('pixiv1', sourcePath: '/virtual/源根/作品1'),
                ]),
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) {
          obs.setRunning(
            kPixivLibraryMergeTaskKind,
            const MigrationProgress(
              stage: 'history',
              completed: 1,
              total: 1,
              processedBytes: 10,
              totalBytes: 20,
            ),
          );
          return completer.future;
        },
        stop: ([String? mergeId]) async => false,
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-confirm-start')),
          settle: false);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('正在合并（后台运行）'), findsOneWidget);
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-stop')),
          settle: false);
      await tester.pump(const Duration(milliseconds: 50));
      expect(
          find.textContaining('正在收尾（历史进度/切换根阶段），不能中途停止'),
          findsOneWidget);
      expect(find.text('正在合并（后台运行）'), findsOneWidget,
          reason: '被拒的停止请求不应中断当前收尾');
      expect(find.textContaining('停止后不自动继续'), findsWidgets);

      final report = _report(
        mergeId: _kMergeId,
        sourceRoot: '/virtual/源根',
        targetRoot: '/virtual/目标库',
        items: <MergeItemPlan>[
          _planItem('pixiv1',
              state: MergeItemState.success,
              sourcePath: '/virtual/源根/作品1'),
        ],
      );
      obs.clearTask();
      completer.complete(PixivLibraryMergeResult(
        mergeId: _kMergeId,
        success: true,
        report: report,
      ));
      await tester.pumpAndSettle();
      expect(find.text('合并成功'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('G4 合并页：结束态、报告/残留入口、失败与安全放弃', () {
    testWidgets('成功终态：当前根=目标、固定摘要 N 项、报告/残留入口可达', (tester) async {
      final obs = _FakeTaskObservation();
      final retainedItems = <MergeRetainedItem>[
        _retainedItem('g4-r-dup', title: '源重复作品'),
        _retainedItem('g4-r-nonpixiv',
            kind: MergeRetainedKind.nonPixivRow,
            reason: 'sourceNonPixivRowRetained',
            title: '源非Pixiv行',
            workId: null,
            exportable: false),
        _retainedItem('g4-r-target-unknown',
            side: MergeSide.target,
            kind: MergeRetainedKind.unknownEntry,
            reason: 'targetUnknownEntryRetained',
            title: '目标未知文件',
            targetPath: '/virtual/目标库/未知文件.txt',
            workId: null,
            exportable: false),
      ];
      final items = <MergeItemPlan>[
        _planItem('pixiv1',
            state: MergeItemState.success,
            sourcePath: '/virtual/源根/作品1'),
        _planItem('pixiv2',
            state: MergeItemState.success,
            sourcePath: '/virtual/源根/作品2'),
      ];
      final report = _report(
        mergeId: _kMergeId,
        sourceRoot: '/virtual/源根',
        targetRoot: '/virtual/目标库',
        items: items,
        retained: retainedItems,
      );
      final stored = MergeStoredReport(
        state: MergeReportReadState.valid,
        mergeId: report.mergeId,
        path: '/virtual/reports/${report.mergeId}.json',
        report: report,
      );
      final fakeService = _FakeResidueService(
        entries: <PixivMergeResidueEntry>[
          for (final item in retainedItems) _residueEntry(item),
        ],
      );
      final deps = _fakeDeps(
        source: '/virtual/源根',
        roots: <String>['/virtual/源根', '/virtual/目标库'],
        observation: obs,
        residueService: fakeService,
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async =>
            _preflight(
          source: '/virtual/源根',
          target: '/virtual/目标库',
          items: <MergeItemPlan>[
            _planItem('pixiv1', sourcePath: '/virtual/源根/作品1'),
            _planItem('pixiv2', sourcePath: '/virtual/源根/作品2'),
          ],
        ),
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) async =>
            PixivLibraryMergeResult(
          mergeId: _kMergeId,
          success: true,
          report: report,
        ),
        readReports: ({options}) => <MergeStoredReport>[stored],
        readReport: (mergeId, {options}) => stored,
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-confirm-start')),
          settle: false);
      await tester.pumpAndSettle();

      expect(find.text('合并成功'), findsOneWidget);
      expect(find.textContaining('当前下载根：/virtual/目标库'), findsOneWidget);
      expect(
          find.text('源根保留的重复/冲突/非 Pixiv/未知项 2 项，仍在原路径，不在应用库展示；目标既有保留项不动'),
          findsOneWidget);
      expect(find.text('可迁移/成功 2'), findsOneWidget);
      expect(find.text('失败 0'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-view-report')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-view-residue')),
          findsOneWidget);
      expect(find.text('正在合并（后台运行）'), findsNothing);

      // 报告入口可达：带 mergeId 直接打开详情。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-view-report')));
      await tester.pumpAndSettle();
      expect(find.byType(PixivLibraryMergeReportDetailPage), findsOneWidget);
      expect(find.textContaining(report.mergeId), findsWidgets);
      expect(find.textContaining('当前下载根：/virtual/目标库'), findsWidgets);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(PixivLibraryMergeReportPage), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('合并成功'), findsOneWidget);

      // 残留入口可达（注入 fake service，不触碰真实 IO）。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-view-residue')));
      await tester.pumpAndSettle();
      expect(find.byType(PixivLibraryMergeResiduePage), findsOneWidget);
      expect(find.textContaining('源根保留项（只读）'), findsOneWidget);
      expect(find.textContaining('源重复作品'), findsWidgets);
      expect(find.textContaining('源非Pixiv行'), findsWidgets);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('合并成功'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('部分完成 + publishIncomplete：显示失败/未处理、当前根仍源、final/staging 与人工处置，不自动继续',
        (tester) async {
      final report = _report(
        mergeId: _kMergeId,
        sourceRoot: '/virtual/源根',
        targetRoot: '/virtual/目标库',
        currentRoot: '/virtual/源根',
        partial: true,
        phase: MergePhase.failed,
        items: <MergeItemPlan>[
          _planItem('pixiv1',
              state: MergeItemState.success,
              sourcePath: '/virtual/源根/作品1'),
          _planItem('pixiv2',
              state: MergeItemState.failed,
              title: '半成品作品',
              reason: 'publishIncomplete',
              failedReason: 'publishIncomplete',
              sourcePath: '/virtual/源根/作品2',
              targetPath: '/virtual/目标库/作品2',
              finalPath: '/virtual/目标库/作品2.part',
              stagingPath: '/virtual/源根/.pixiv_merge_staging/pixiv2'),
          _planItem('pixiv3',
              state: MergeItemState.unprocessed,
              title: '未处理作品',
              reason: 'unprocessed',
              sourcePath: '/virtual/源根/作品3'),
        ],
        retained: <MergeRetainedItem>[
          _retainedItem('g4-publish',
              kind: MergeRetainedKind.failed,
              reason: 'publishIncomplete',
              title: '半成品作品',
              workId: 'pixiv2',
              itemKey: 'root|pixiv2',
              sourcePath: '/virtual/源根/作品2',
              targetPath: '/virtual/目标库/作品2.part'),
          _retainedItem('g4-unprocessed',
              kind: MergeRetainedKind.unprocessed,
              reason: 'unprocessed',
              title: '未处理作品',
              workId: 'pixiv3',
              sourcePath: '/virtual/源根/作品3'),
        ],
        lastError: '发布后写入失败：模拟 ENOSPC',
      );
      final stored = MergeStoredReport(
        state: MergeReportReadState.valid,
        mergeId: report.mergeId,
        path: '/virtual/reports/${report.mergeId}.json',
        report: report,
      );
      final deps = _fakeDeps(
        source: '/virtual/源根',
        readJournalStatus: ({options}) => _journalStatus(
          mergeId: _kMergeId,
          sourceRoot: '/virtual/源根',
          targetRoot: '/virtual/目标库',
          phase: MergePhase.failed,
          targetWritesStarted: true,
        ),
        readJournal: ({options}) => MergeJournalReadResult(
          state: MergeJournalReadState.valid,
          path: '/fake/data/pixiv_library_merge/journal.json',
          journal: _journal(
            mergeId: _kMergeId,
            sourceRoot: '/virtual/源根',
            targetRoot: '/virtual/目标库',
            phase: MergePhase.failed,
            targetWritesStarted: true,
          ),
        ),
        readReports: ({options}) => <MergeStoredReport>[stored],
        readReport: (mergeId, {options}) => stored,
        resume: ({options}) async {
          throw StateError('不应当自动继续');
        },
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));

      expect(find.text('未完成的 Pixiv 库合并（不会自动继续）'), findsOneWidget);
      expect(find.textContaining('部分完成，可继续合并'), findsWidgets);
      expect(find.textContaining('当前下载根：/virtual/源根'), findsOneWidget);
      expect(find.text('可迁移/成功 1'), findsOneWidget);
      expect(find.text('失败 1'), findsOneWidget);
      expect(find.text('未处理 1'), findsOneWidget);
      expect(find.textContaining('发布半成品需人工处置'), findsOneWidget);
      expect(find.textContaining('final：/virtual/目标库/作品2.part'),
          findsOneWidget);
      expect(
          find.textContaining('staging：/virtual/源根/.pixiv_merge_staging/pixiv2'),
          findsOneWidget);
      expect(find.textContaining('人工处置步骤：'), findsOneWidget);
      expect(find.textContaining('保留/移走'), findsWidgets);
      expect(find.textContaining('不要覆盖、清空或让应用自动重写 final'), findsWidgets);
      expect(find.textContaining('不自动成功'), findsWidgets);
      expect(find.text('合并成功'), findsNothing,
          reason: 'publishIncomplete 不能显示自动成功承诺');
      expect(find.byKey(const ValueKey('pixiv-merge-resume')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-view-report')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-view-residue')),
          findsOneWidget);
      expect(find.text('正在合并（后台运行）'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('开始被拒：预检异常与运行异常都给可读错误，不崩溃、不误报成功', (tester) async {
      final obs = _FakeTaskObservation();
      var startCalls = 0;
      final deps = _fakeDeps(
        source: '/virtual/源根',
        roots: <String>['/virtual/目标库'],
        observation: obs,
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async =>
            _preflight(
                source: '/virtual/源根',
                target: '/virtual/目标库',
                items: <MergeItemPlan>[
                  _planItem('pixiv1', sourcePath: '/virtual/源根/作品1'),
                ]),
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) async {
          startCalls++;
          throw StateError('空间不足或权限被拒：测试错误');
        },
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-confirm-start')),
          settle: true);
      expect(startCalls, 1);
      expect(find.textContaining('空间不足或权限被拒：测试错误'), findsOneWidget);
      expect(find.text('合并成功'), findsNothing);
      expect(find.text('正在合并（后台运行）'), findsNothing);
      expect(find.text('只读预检结果'), findsOneWidget);
      expect(find.text('开始合并'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 运行前重新预检拒绝（预检异常带 blockers）：错误必须显示，不能进入后台假运行。
      final deps2 = _fakeDeps(
        source: '/virtual/源根',
        roots: <String>['/virtual/目标库'],
        observation: obs,
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async =>
            _preflight(
                source: '/virtual/源根',
                target: '/virtual/目标库',
                items: <MergeItemPlan>[
                  _planItem('pixiv1', sourcePath: '/virtual/源根/作品1'),
                ]),
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) async {
          throw PixivLibraryMergePreflightException(const <MergeBlocker>[
            MergeBlocker(
              code: 'fingerprintChanged',
              message: '库状态已变化，请重新预检',
            ),
          ]);
        },
      );
      await _pump(tester, PixivLibraryMergePage(
        key: UniqueKey(),
        dependencies: deps2,
      ));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-confirm-start')),
          settle: true);
      expect(find.textContaining('Pixiv 库合并预检未通过'), findsWidgets);
      expect(find.text('合并成功'), findsNothing);
      expect(find.text('正在合并（后台运行）'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('重进后观察到任务结束：从持久报告进入成功终态，不自动 resume', (tester) async {
      final obs = _FakeTaskObservation();
      var journalValid = true;
      MergeReport? storedReport;
      var resumeCalls = 0;
      final report = _report(
        mergeId: _kMergeId,
        sourceRoot: '/virtual/源根',
        targetRoot: '/virtual/目标库',
        items: <MergeItemPlan>[
          _planItem('pixiv1',
              state: MergeItemState.success,
              sourcePath: '/virtual/源根/作品1'),
          _planItem('pixiv2',
              state: MergeItemState.success,
              sourcePath: '/virtual/源根/作品2'),
        ],
      );
      final deps = _fakeDeps(
        source: '/virtual/源根',
        observation: obs,
        readJournalStatus: ({options}) => journalValid
            ? _journalStatus(
                mergeId: _kMergeId,
                sourceRoot: '/virtual/源根',
                targetRoot: '/virtual/目标库',
                phase: MergePhase.items,
                targetWritesStarted: true,
              )
            : const MergeJournalStatus(
                state: MergeJournalReadState.missing, path: ''),
        readJournal: ({options}) => journalValid
            ? MergeJournalReadResult(
                state: MergeJournalReadState.valid,
                path: '/fake/data/pixiv_library_merge/journal.json',
                journal: _journal(
                  mergeId: _kMergeId,
                  sourceRoot: '/virtual/源根',
                  targetRoot: '/virtual/目标库',
                  phase: MergePhase.items,
                  targetWritesStarted: true,
                ),
              )
            : const MergeJournalReadResult(
                state: MergeJournalReadState.missing, path: ''),
        readReports: ({options}) => <MergeStoredReport>[
          if (storedReport != null)
            MergeStoredReport(
              state: MergeReportReadState.valid,
              mergeId: storedReport.mergeId,
              path: '/virtual/reports/${storedReport.mergeId}.json',
              report: storedReport,
            ),
        ],
        resume: ({options}) async {
          resumeCalls++;
          return const PixivLibraryMergeResult(noop: true);
        },
      );
      obs.setRunning(
        kPixivLibraryMergeTaskKind,
        const MigrationProgress(
          stage: 'items',
          completed: 1,
          total: 2,
          currentEntry: '作品2',
          processedBytes: 5,
          totalBytes: 10,
        ),
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      expect(find.text('正在合并（后台运行）'), findsOneWidget);
      expect(find.textContaining('已完成 1/2 项'), findsOneWidget);
      expect(resumeCalls, 0);

      // 模拟后台任务自己收尾：journal 已归档删除、报告持久、任务壳 current=null。
      journalValid = false;
      storedReport = report;
      obs.clearTask();
      await tester.pumpAndSettle();
      expect(find.text('合并成功'), findsOneWidget);
      expect(find.textContaining('当前下载根：/virtual/目标库'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-view-report')),
          findsOneWidget);
      expect(resumeCalls, 0, reason: '观察结果不代表自动 resume');
      expect(tester.takeException(), isNull);
    });

    testWidgets('安全放弃：无目标写入时可确认，只清自有 journal/.part；不删源/目标已有', (tester) async {
      final dataDir = Directory(p.join(workspace.path, 'abandon_ui_data'))
        ..createSync(recursive: true);
      final srcDir = Directory(p.join(dataDir.path, 'src'))..createSync();
      final tgtDir = Directory(p.join(dataDir.path, 'target'))..createSync();
      final srcKeep = File(p.join(srcDir.path, '保留.txt'))
        ..writeAsStringSync('source-keep');
      final tgtKeep = File(p.join(tgtDir.path, '已有.txt'))
        ..writeAsStringSync('target-keep');
      final journalFile =
          File(p.join(dataDir.path, 'pixiv_library_merge', 'journal.json'))
            ..parent.createSync(recursive: true);
      journalFile.writeAsStringSync(jsonEncode(_journal(
        mergeId: 'merge-abandon-ui-001',
        sourceRoot: srcDir.path,
        targetRoot: tgtDir.path,
        phase: MergePhase.prepared,
        targetWritesStarted: false,
      ).toJson()));
      final partFile = File('${journalFile.path}.part')
        ..writeAsStringSync('own-part');
      var abandonCalls = 0;
      final deps = PixivLibraryMergeUiDependencies(
        options: PixivLibraryMergeOptions(dataPath: dataDir.path),
        readSourceRoot: () => srcDir.path,
        readRegisteredRoots: () => const <String>[],
        pickDirectory: (context, {initialPath}) async => null,
        pickExportDirectory: (context, {initialPath}) async => null,
        abandon: ({PixivLibraryMergeOptions? options}) async {
          abandonCalls++;
          // 模拟 D 放弃：仅清自有 journal/.part（不触碰源/目标/既有文件）。
          final journal = File(p.join(
              dataDir.path, 'pixiv_library_merge', 'journal.json'));
          if (journal.existsSync()) journal.deleteSync();
          final part = File('${journal.path}.part');
          if (part.existsSync()) part.deleteSync();
          return true;
        },
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      expect(find.text('未完成的 Pixiv 库合并（不会自动继续）'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-abandon')),
          findsOneWidget);
      expect(find.text('放弃此合并'), findsOneWidget);

      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-abandon')));
      expect(find.byKey(const ValueKey('pixiv-merge-abandon-dialog')),
          findsOneWidget);
      expect(
          find.textContaining('只清理自有的合并 journal/.part 与内存闸门'),
          findsOneWidget);
      expect(find.textContaining('不会删除源根或目标库中的任何文件/记录'),
          findsOneWidget);
      expect(abandonCalls, 0);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-abandon-confirm')));
      expect(abandonCalls, 1);
      expect(journalFile.existsSync(), isFalse);
      expect(partFile.existsSync(), isFalse);
      expect(find.textContaining('已放弃这次合并'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-abandon')), findsNothing);
      expect(find.text('未完成的 Pixiv 库合并（不会自动继续）'), findsNothing);
      expect(find.text('只读预检结果'), findsNothing,
          reason: '放弃后回到预检前，不自动开始预检/恢复');
      expect(srcKeep.readAsStringSync(), 'source-keep');
      expect(tgtKeep.readAsStringSync(), 'target-keep');
      expect(srcDir.listSync().length, 1);
      expect(tgtDir.listSync().length, 1);
      expect(find.textContaining('回滚'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('放弃窗口外不显示按钮：targetWritesStarted / ownedPaths 证据 / 磁盘 probe 任一存在',
        (tester) async {
      Future<void> checkHidden({
        required String name,
        required bool writesStarted,
        Map<String, Object?> ownedPaths = const <String, Object?>{},
        bool createProbeFile = false,
      }) async {
        final dataDir = Directory(p.join(workspace.path, 'abandon_hidden_$name'))
          ..createSync(recursive: true);
        final srcDir = Directory(p.join(dataDir.path, 'src'))..createSync();
        final tgtDir = Directory(p.join(dataDir.path, 'target'))..createSync();
        final mergeId = 'merge-abandon-$name';
        final journalFile =
            File(p.join(dataDir.path, 'pixiv_library_merge', 'journal.json'))
              ..parent.createSync(recursive: true);
        journalFile.writeAsStringSync(jsonEncode(_journal(
          mergeId: mergeId,
          sourceRoot: srcDir.path,
          targetRoot: tgtDir.path,
          phase: MergePhase.prepared,
          targetWritesStarted: writesStarted,
          ownedPaths: ownedPaths,
        ).toJson()));
        File? probe;
        if (createProbeFile) {
          probe = File(p.join(srcDir.path, '.pixiv_merge_probe_$mergeId'))
            ..writeAsStringSync('probe');
        }
        final deps = PixivLibraryMergeUiDependencies(
          options: PixivLibraryMergeOptions(dataPath: dataDir.path),
          readSourceRoot: () => srcDir.path,
          readRegisteredRoots: () => const <String>[],
          pickDirectory: (context, {initialPath}) async => null,
          pickExportDirectory: (context, {initialPath}) async => null,
        );
        await _pump(tester, PixivLibraryMergePage(
          key: UniqueKey(),
          dependencies: deps,
        ));
        expect(find.byKey(const ValueKey('pixiv-merge-abandon')),
            findsNothing,
            reason: '$name：窗口外不能提供放弃入口');
        expect(find.text('放弃此合并'), findsNothing);
        expect(find.byKey(const ValueKey('pixiv-merge-resume')),
            findsOneWidget);
        expect(find.textContaining('回滚'), findsNothing);
        if (probe != null) probe.deleteSync();
      }

      await checkHidden(name: 'writes', writesStarted: true);
      await checkHidden(
        name: 'owned',
        writesStarted: false,
        ownedPaths: const <String, Object?>{
          'probes': <String>['/virtual/target/.pixiv_merge_probe_x'],
        },
      );
      await checkHidden(
        name: 'probe',
        writesStarted: false,
        createProbeFile: true,
      );
      await checkHidden(
        name: 'staging',
        writesStarted: false,
        ownedPaths: const <String, Object?>{
          'stagingItems': <String>['/virtual/target/.pixiv_merge_staging/item'],
        },
      );
    });
  });

  group('G5 持久报告页：列表、详情、筛选、逐项保留与损坏/空态', () {
    MergeReport buildReport(String id) {
      const sourceRoot = '/virtual/源根';
      const targetRoot = '/virtual/目标库';
      final items = <MergeItemPlan>[
        _planItem('succ',
            state: MergeItemState.success,
            title: '成功作品',
            sourcePath: '$sourceRoot/成功作品',
            targetPath: '$targetRoot/成功作品'),
        _planItem('dup',
            state: MergeItemState.duplicate,
            title: '重复作品',
            reason: 'duplicateInTarget',
            sourcePath: '$sourceRoot/重复作品',
            targetPath: '$targetRoot/重复作品'),
        _planItem('con',
            state: MergeItemState.conflict,
            title: '冲突作品',
            reason: 'targetSameIdDifferentContent',
            sourcePath: '$sourceRoot/冲突作品'),
        _planItem('fail',
            state: MergeItemState.failed,
            title: '失败作品',
            reason: 'targetCoverRegistrationFailed',
            failedReason: 'targetCoverRegistrationFailed',
            sourcePath: '$sourceRoot/失败作品',
            targetPath: '$targetRoot/失败作品'),
        _planItem('unt',
            state: MergeItemState.unprocessed,
            title: '未处理作品',
            reason: 'unprocessed',
            sourcePath: '$sourceRoot/未处理作品'),
      ];
      final retained = <MergeRetainedItem>[
        _retainedItem('source-dup',
            title: '源重复作品',
            workId: 'pixiv2',
            sourcePath: '$sourceRoot/重复作品',
            itemKey: 'root|dup'),
        _retainedItem('source-conflict',
            kind: MergeRetainedKind.conflict,
            reason: 'targetSameIdDifferentContent',
            title: '源冲突作品',
            workId: 'pixiv3',
            sourcePath: '$sourceRoot/冲突作品',
            itemKey: 'root|con',
            exists: false,
            accessible: false,
            exportable: false),
        _retainedItem('source-nonpixiv',
            kind: MergeRetainedKind.nonPixivRow,
            reason: 'sourceNonPixivRowRetained',
            title: '源非Pixiv行',
            workId: null,
            rowId: 'legacy-1',
            sourcePath: '$sourceRoot/旧行',
            exportable: false),
        _retainedItem('target-nonpixiv',
            side: MergeSide.target,
            kind: MergeRetainedKind.nonPixivRow,
            reason: 'targetNonPixivRowRetained',
            title: '目标非Pixiv行',
            workId: null,
            rowId: 'target-row-1',
            targetPath: '$targetRoot/目标旧行',
            exportable: false),
        _retainedItem('target-unknown-a1',
            side: MergeSide.target,
            kind: MergeRetainedKind.unknownEntry,
            reason: 'targetUnknownEntryRetained',
            title: '目标未知A1',
            workId: null,
            targetPath: '$targetRoot/未知A1.txt',
            folder: '目标文件夹A',
            exportable: false),
        _retainedItem('target-unknown-a2',
            side: MergeSide.target,
            kind: MergeRetainedKind.unknownEntry,
            reason: 'targetUnknownEntryRetained',
            title: '目标未知A2',
            workId: null,
            targetPath: '$targetRoot/未知A2.txt',
            folder: '目标文件夹A',
            exportable: false),
        _retainedItem('target-unknown-b',
            side: MergeSide.target,
            kind: MergeRetainedKind.unknownEntry,
            reason: 'targetUnknownEntryRetained',
            title: '目标未知B',
            workId: null,
            targetPath: '$targetRoot/未知B.txt',
            folder: '目标文件夹B',
            exportable: false),
      ];
      return _report(
        mergeId: id,
        sourceRoot: sourceRoot,
        targetRoot: targetRoot,
        items: items,
        retained: retained,
      );
    }

    testWidgets('列表+详情：持久 JSON 渲染、状态筛选、路径筛选、复制、目标未知按 folder 折叠、残留入口、重建可读',
        (tester) async {
      final dataDir = Directory(p.join(workspace.path, 'report_ui_data'))
        ..createSync(recursive: true);
      const id = 'merge-report-ui-001';
      final report = buildReport(id);
      _writeReportToStoreSync(dataDir.path, report);
      final reportsDir = Directory(p.join(dataDir.path, 'pixiv_library_merge', 'reports'));
      File(p.join(reportsDir.path, 'merge-broken-ui.json'))
          .writeAsStringSync('{ this is not valid json');
      final options = PixivLibraryMergeOptions(dataPath: dataDir.path);
      final fakeService = _FakeResidueService(entries: <PixivMergeResidueEntry>[
        for (final item in report.retainedItems) _residueEntry(item),
      ]);
      final clipboard = _mockClipboard(tester);

      Widget page() => PixivLibraryMergeReportPage(
            options: options,
            residueService: fakeService,
          );
      await _pump(tester, page());

      expect(find.text('Pixiv 库合并报告'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-report-card-$id')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-report-corrupt-merge-broken-ui')),
          findsOneWidget);
      expect(find.text('报告损坏 / 无法读取'), findsOneWidget);
      expect(find.textContaining('报告不是合法 JSON'), findsOneWidget);
      expect(find.textContaining('/virtual/源根'), findsWidgets);
      expect(find.textContaining('/virtual/目标库'), findsWidgets);
      expect(find.text('成功 1'), findsOneWidget);
      expect(find.text('重复 1'), findsOneWidget);
      expect(find.text('冲突 1'), findsOneWidget);
      expect(find.text('失败 1'), findsOneWidget);
      expect(find.text('未处理 1'), findsOneWidget);
      expect(find.text('合并成功'), findsOneWidget);

      await _tap(tester, find.byKey(const ValueKey('pixiv-report-card-$id')));
      expect(find.byType(PixivLibraryMergeReportDetailPage), findsOneWidget);
      expect(find.textContaining('处理项（5/5）'), findsOneWidget);
      expect(find.textContaining('保留项 / 未移动项'), findsOneWidget);
      expect(find.textContaining('报告共 7 条；当前筛选显示 7 条'), findsOneWidget);
      for (final key in <String>['succ', 'dup', 'con', 'fail', 'unt']) {
        expect(find.byKey(ValueKey('pixiv-report-item-root|$key')),
            findsOneWidget);
      }
      expect(
          find.textContaining(
              '源根保留的重复/冲突/非 Pixiv/未知项 3 项，仍在原路径，不在应用库展示；目标既有保留项不动'),
          findsWidgets);
      expect(find.textContaining('/virtual/源根/重复作品'), findsWidgets);
      expect(find.textContaining('可访问：否'), findsWidgets);

      // 状态筛选 chips：重复 → 只显示重复项；全部 → 恢复。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-report-status-duplicate')));
      expect(find.byKey(const ValueKey('pixiv-report-item-root|dup')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-report-item-root|succ')),
          findsNothing);
      expect(find.textContaining('处理项（1/5）'), findsOneWidget);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-report-status-all')));
      expect(find.byKey(const ValueKey('pixiv-report-item-root|succ')),
          findsOneWidget);

      // 路径/标题筛选保留项。
      await tester.enterText(
        find.byKey(const ValueKey('pixiv-report-retained-path-filter')),
        '源非Pixiv行',
      );
      await tester.pump();
      expect(find.textContaining('当前筛选显示 1 条'), findsOneWidget);
      expect(
          find.byKey(const ValueKey('pixiv-report-retained-source-nonpixiv')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-report-retained-source-dup')),
          findsNothing);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-report-retained-clear-filter')));
      expect(find.textContaining('当前筛选显示 7 条'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-report-retained-source-dup')),
          findsOneWidget);

      // 目标未知项折叠：未展开不显示具体路径；展开后逐条可见。
      expect(find.textContaining('/virtual/目标库/未知A1.txt'), findsNothing);
      expect(find.textContaining('/virtual/目标库/未知B.txt'), findsNothing);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-report-target-folder-目标文件夹A')));
      expect(find.textContaining('/virtual/目标库/未知A1.txt'), findsOneWidget);
      expect(find.textContaining('/virtual/目标库/未知A2.txt'), findsOneWidget);
      expect(find.textContaining('/virtual/目标库/未知B.txt'), findsNothing);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-report-target-folder-目标文件夹B')));
      expect(find.textContaining('/virtual/目标库/未知B.txt'), findsOneWidget);

      // 复制路径（不依赖 Snackbar：当前页内文字提示 + Clipboard）。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-report-copy-retained-source-dup')));
      expect(
        clipboard.any((call) =>
            call.method == 'Clipboard.setData' &&
            (call.arguments as Map)['text'] == '/virtual/源根/重复作品'),
        isTrue,
      );
      expect(find.textContaining('已复制路径：/virtual/源根/重复作品'), findsOneWidget);

      // 每条保留项的「查看/导出残留」可达（fake service）。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-report-residue-source-dup')));
      await tester.pumpAndSettle();
      expect(find.byType(PixivLibraryMergeResiduePage), findsOneWidget);
      expect(find.textContaining('源根保留项（只读）'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(PixivLibraryMergeReportDetailPage), findsOneWidget);

      // 回列表；打开损坏报告条目 → 明确错误，不崩溃、不删文件。
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(PixivLibraryMergeReportPage), findsOneWidget);
      await _tap(tester, find.text('查看错误详情'));
      expect(find.text('无法显示报告'), findsOneWidget);
      expect(find.textContaining('报告不是合法 JSON'), findsWidgets);
      expect(find.textContaining('报告路径：'), findsOneWidget);
      expect(File(p.join(reportsDir.path, 'merge-broken-ui.json')).existsSync(),
          isTrue);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // 重建整个页面仍从持久报告读取。
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await _pump(tester, page());
      expect(find.byKey(const ValueKey('pixiv-report-card-$id')),
          findsOneWidget);
      expect(find.text('成功 1'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('pixiv-report-card-$id')));
      await tester.pumpAndSettle();
      expect(find.byType(PixivLibraryMergeReportDetailPage), findsOneWidget);
      expect(find.textContaining('/virtual/源根/重复作品'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('空报告与缺失 report：空态可开、可重试，不崩溃', (tester) async {
      final dataDir = Directory(p.join(workspace.path, 'report_ui_empty'))
        ..createSync(recursive: true);
      final options = PixivLibraryMergeOptions(dataPath: dataDir.path);
      await _pump(
        tester,
        PixivLibraryMergeReportPage(options: options),
      );
      expect(find.text('还没有 Pixiv 库合并报告'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-report-refresh')),
          findsOneWidget);
      await _tap(tester, find.byKey(const ValueKey('pixiv-report-refresh')));
      expect(find.text('还没有 Pixiv 库合并报告'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 带 initialMergeId 但不存在的报告：明确提示，不抛异常。
      await _pump(
        tester,
        PixivLibraryMergeReportPage(
          key: UniqueKey(),
          options: options,
          initialMergeId: 'merge-report-not-here',
        ),
      );
      expect(find.textContaining('报告不存在（mergeId=merge-report-not-here）'),
          findsOneWidget);
      expect(find.text('还没有 Pixiv 库合并报告'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('未知原因码/未知 JSON 字段容错；publishIncomplete 详情显示 final/staging 与人工处置步骤',
        (tester) async {
      final dataDir = Directory(p.join(workspace.path, 'report_ui_unknown'))
        ..createSync(recursive: true);
      const id = 'merge-report-unknown-001';
      const sourceRoot = '/virtual/源根';
      const targetRoot = '/virtual/目标库';
      final report = _report(
        mergeId: id,
        sourceRoot: sourceRoot,
        targetRoot: targetRoot,
        currentRoot: sourceRoot,
        partial: true,
        phase: MergePhase.failed,
        items: <MergeItemPlan>[
          _planItem('pub',
              state: MergeItemState.failed,
              title: '半成品作品',
              reason: 'publishIncomplete',
              failedReason: 'publishIncomplete',
              sourcePath: '$sourceRoot/半成品作品',
              targetPath: '$targetRoot/半成品作品',
              finalPath: '$targetRoot/半成品作品.part',
              stagingPath: '$sourceRoot/.pixiv_merge_staging/pub',
              handlingSteps: '人工处置：保留或移走半成品后再显式恢复（测试）。'),
          _planItem('future',
              state: MergeItemState.unprocessed,
              title: '未来原因作品',
              reason: 'futureUnknownCodeXYZ',
              sourcePath: '$sourceRoot/未来原因作品'),
        ],
        retained: <MergeRetainedItem>[
          _retainedItem('unknown-retained',
              kind: MergeRetainedKind.unprocessed,
              reason: 'futureRetainedCodeXYZ',
              title: '未来原因保留项',
              sourcePath: '$sourceRoot/未来原因作品'),
        ],
      );
      final map = report.toJson();
      map['unknownTopLevelField'] = <String, Object?>{'future': 1};
      ((map['items'] as List).first as Map<String, Object?>)['unknownItemField'] =
          'ignored';
      ((map['retainedItems'] as List).first as Map<String, Object?>)
          ['unknownRetainedField'] = true;
      final reportsDir =
          Directory(p.join(dataDir.path, 'pixiv_library_merge', 'reports'))
            ..createSync(recursive: true);
      File(p.join(reportsDir.path, '$id.json'))
          .writeAsStringSync(jsonEncode(map));
      final options = PixivLibraryMergeOptions(dataPath: dataDir.path);
      await _pump(tester, PixivLibraryMergeReportPage(options: options));
      expect(find.byKey(const ValueKey('pixiv-report-card-$id')),
          findsOneWidget);
      expect(find.textContaining('部分完成，可继续合并'), findsWidgets);
      await _tap(tester, find.byKey(const ValueKey('pixiv-report-card-$id')));
      expect(find.byType(PixivLibraryMergeReportDetailPage), findsOneWidget);
      expect(find.textContaining('发布半成品需人工处置'), findsWidgets);
      expect(find.textContaining('final：$targetRoot/半成品作品.part'),
          findsWidgets);
      expect(find.textContaining('staging：$sourceRoot/.pixiv_merge_staging/pub'),
          findsWidgets);
      expect(find.textContaining('人工处置：保留或移走半成品后再显式恢复（测试）。'),
          findsWidgets);
      expect(find.textContaining('futureUnknownCodeXYZ'), findsWidgets);
      expect(find.textContaining('futureRetainedCodeXYZ'), findsWidgets);
      expect(find.text('合并成功'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('G6 残留页 UI：只读列表/清单、筛选、导出结果与空/损坏态', () {
    testWidgets('保留项筛选、只读目录清单、复制、导出选中/全部、逐项成败与实时刷新',
        (tester) async {
      const sourceRoot = '/virtual/源根';
      const targetRoot = '/virtual/目标库';
      const mergeId = 'merge-residue-ui-001';
      final retained = <MergeRetainedItem>[
        _retainedItem('res-src-dup',
            title: '源重复作品',
            workId: 'pixiv10',
            itemKey: 'root|a',
            sourcePath: '$sourceRoot/作品A.zip'),
        _retainedItem('res-src-dir',
            kind: MergeRetainedKind.unknownEntry,
            reason: 'sourceUnknownEntryRetained',
            title: '源未知目录',
            workId: null,
            folder: '源文件夹',
            sourcePath: '$sourceRoot/未知目录',
            isDirectory: true,
            bytes: 2048),
        _retainedItem('res-src-mini',
            kind: MergeRetainedKind.nonPixivRow,
            reason: 'sourceNonPixivRowRetained',
            title: '源非Pixiv行',
            workId: null,
            rowId: 'legacy-2',
            sourcePath: '$sourceRoot/说明.txt',
            exportable: false),
        _retainedItem('res-invalid',
            kind: MergeRetainedKind.conflict,
            reason: 'targetSameIdDifferentContent',
            title: '越界保留项',
            sourcePath: '/outside/evil.txt',
            exportable: false),
        _retainedItem('res-target',
            side: MergeSide.target,
            kind: MergeRetainedKind.unknownEntry,
            reason: 'targetUnknownEntryRetained',
            title: '目标未知文件',
            workId: null,
            targetPath: '$targetRoot/旧文件.txt',
            exportable: false),
        _retainedItem('res-target-row',
            side: MergeSide.target,
            kind: MergeRetainedKind.nonPixivRow,
            reason: 'targetNonPixivRowRetained',
            title: '目标非Pixiv行',
            workId: null,
            rowId: 'target-row-2',
            targetPath: '$targetRoot/旧行',
            exportable: false),
      ];
      final report = _report(
        mergeId: mergeId,
        sourceRoot: sourceRoot,
        targetRoot: targetRoot,
        partial: true,
        phase: MergePhase.stopped,
        retained: retained,
      );
      final entries = <PixivMergeResidueEntry>[
        _residueEntry(retained[0], bytes: 1024),
        _residueEntry(retained[1], isDirectory: true, bytes: 2048),
        _residueEntry(retained[2], bytes: 12),
        _residueEntry(retained[3],
            path: '/outside/evil.txt',
            invalid: true,
            exists: false,
            accessible: false,
            error: '报告路径不在该侧记录根内（invalidReportPath）'),
        _residueEntry(retained[4], bytes: 300),
        _residueEntry(retained[5], bytes: 30),
      ];
      const exportResult = PixivMergeResidueExportResult(
        success: true,
        sessionDirectory: '/virtual/导出会话',
        destination: '/virtual/导出目的地',
        manifestPath: '/virtual/导出会话/export_manifest.json',
        items: <PixivMergeResidueExportItemResult>[
          PixivMergeResidueExportItemResult(
            retainedKey: 'res-src-dup',
            title: '源重复作品',
            sourcePath: '/virtual/源根/作品A.zip',
            targetPath: '/virtual/导出会话/作品A.zip',
            relativePath: '作品A.zip',
            success: true,
            bytes: 1024,
          ),
          PixivMergeResidueExportItemResult(
            retainedKey: 'res-src-dir',
            title: '源未知目录',
            sourcePath: '/virtual/源根/未知目录',
            targetPath: '/virtual/导出会话/未知目录',
            relativePath: '未知目录',
            success: false,
            error: '读回 sha256 不一致',
          ),
        ],
      );
      final service = _FakeResidueService(
        entries: entries,
        exportResult: exportResult,
        listings: const <String, PixivMergeResidueListing>{
          '$sourceRoot/未知目录': PixivMergeResidueListing(
            entries: <PixivMergeResidueFsEntry>[
              PixivMergeResidueFsEntry(
                name: '内层文件.txt',
                path: '$sourceRoot/未知目录/内层文件.txt',
                exists: true,
                accessible: true,
                isDirectory: false,
                isLink: false,
                bytes: 5,
              ),
              PixivMergeResidueFsEntry(
                name: '链接项',
                path: '$sourceRoot/未知目录/链接项',
                exists: true,
                accessible: false,
                isDirectory: false,
                isLink: true,
                error: '链接，不跟随',
              ),
            ],
          ),
        },
      );
      final clipboard = _mockClipboard(tester);
      await _pump(
        tester,
        PixivLibraryMergeResiduePage(
          report: report,
          mergeId: mergeId,
          service: service,
          pickDirectory: (context, {initialPath}) async => '/virtual/导出目的地',
        ),
      );

      expect(find.textContaining('源根保留项（只读）'), findsOneWidget);
      for (final path in <String>[
        '$sourceRoot/作品A.zip',
        '$sourceRoot/未知目录',
        '$sourceRoot/说明.txt',
        '$targetRoot/旧文件.txt',
        '$targetRoot/旧行',
        '/outside/evil.txt',
      ]) {
        expect(find.textContaining(path), findsWidgets);
      }
      expect(find.textContaining('源侧保留 4 项'), findsOneWidget);
      expect(find.textContaining('目标侧只读 2 项'), findsOneWidget);
      expect(find.textContaining('当前：路径无效或不安全（不浏览、不导出）'),
          findsOneWidget);
      expect(find.textContaining('目标侧只读，不导出'), findsWidgets);
      expect(find.text('可导出 3 项'), findsOneWidget);
      final targetCheckbox = tester.widget<Checkbox>(find.byKey(
          const ValueKey('pixiv-residue-select-res-target')));
      expect(targetCheckbox.onChanged, isNull,
          reason: '目标侧保留项只读，不可导出');
      final invalidCheckbox = tester.widget<Checkbox>(
          find.byKey(const ValueKey('pixiv-residue-select-res-invalid')));
      expect(invalidCheckbox.onChanged, isNull);
      final invalidView = tester.widget<OutlinedButton>(
          find.byKey(const ValueKey('pixiv-residue-view-res-invalid')));
      expect(invalidView.onPressed, isNull,
          reason: '越界/不安全路径不能浏览');

      // 侧筛选。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-residue-side-source')));
      expect(find.byKey(const ValueKey('pixiv-residue-entry-res-target')),
          findsNothing);
      expect(find.byKey(const ValueKey('pixiv-residue-entry-res-src-dup')),
          findsOneWidget);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-residue-side-all')));
      expect(find.byKey(const ValueKey('pixiv-residue-entry-res-target')),
          findsOneWidget);

      // 类别/文件夹筛选（调用 Dropdown 的 onChanged，等价于用户选择）。
      final kindDropdown = tester.widget<DropdownButton<MergeRetainedKind?>>(
          find.byKey(const ValueKey('pixiv-residue-kind-filter')));
      kindDropdown.onChanged!(MergeRetainedKind.unknownEntry);
      await tester.pump();
      expect(find.byKey(const ValueKey('pixiv-residue-entry-res-src-dir')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-residue-entry-res-target')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-residue-entry-res-src-dup')),
          findsNothing);
      final kindDropdown2 = tester.widget<DropdownButton<MergeRetainedKind?>>(
          find.byKey(const ValueKey('pixiv-residue-kind-filter')));
      kindDropdown2.onChanged!(null);
      await tester.pump();
      final folderDropdown = tester.widget<DropdownButton<String?>>(
          find.byKey(const ValueKey('pixiv-residue-folder-filter')));
      folderDropdown.onChanged!('源文件夹');
      await tester.pump();
      expect(find.byKey(const ValueKey('pixiv-residue-entry-res-src-dir')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-residue-entry-res-src-dup')),
          findsNothing);
      final folderDropdown2 = tester.widget<DropdownButton<String?>>(
          find.byKey(const ValueKey('pixiv-residue-folder-filter')));
      folderDropdown2.onChanged!(null);
      await tester.pump();

      // 选一个源侧项 → 导出选中；服务只收到该 retainedKey。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-residue-select-res-src-dup')));
      expect(find.text('导出选中（1）'), findsOneWidget);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-residue-export-selected')));
      expect(service.exportCalls.length, 1);
      expect(service.exportCalls.single.destination, '/virtual/导出目的地');
      expect(service.exportCalls.single.keys, <String>{'res-src-dup'});
      expect(find.text('导出完成：成功 1 项，失败 1 项。'), findsOneWidget);
      expect(find.textContaining('/virtual/导出会话/作品A.zip'), findsOneWidget);
      expect(find.textContaining('失败 · 源未知目录'), findsOneWidget);
      expect(find.textContaining('读回 sha256 不一致'), findsOneWidget);
      expect(find.textContaining('导出目录：/virtual/导出会话'), findsOneWidget);

      // 导出全部：retainedKeys == null（全部源侧）。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-residue-export-all')));
      expect(service.exportCalls.length, 2);
      expect(service.exportCalls[1].keys, isNull);
      expect(service.exportCalls[1].destination, '/virtual/导出目的地');

      // 只读目录清单：直属文件/链接可见，不跟随链接；返回列表。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-residue-view-res-src-dir')));
      await tester.pumpAndSettle();
      expect(find.textContaining('只读清单 · 源根'), findsOneWidget);
      expect(find.text('内层文件.txt'), findsOneWidget);
      expect(find.textContaining('链接，不跟随'), findsWidgets);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-residue-browse-back')));
      expect(find.byKey(const ValueKey('pixiv-residue-entry-res-src-dir')),
          findsOneWidget);

      // 复制路径。
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-residue-copy-res-src-dup')));
      expect(
        clipboard.any((call) =>
            call.method == 'Clipboard.setData' &&
            (call.arguments as Map)['text'] == '$sourceRoot/作品A.zip'),
        isTrue,
      );
      expect(find.textContaining('已复制路径：$sourceRoot/作品A.zip'),
          findsOneWidget);

      // 实时刷新：报告里写 accessible=true，但文件此时不存在 → 当前状态翻转，
      // 不可导出，不能自行发起导出。
      final dupIndex =
          entries.indexWhere((entry) => entry.item.retainedKey == 'res-src-dup');
      entries[dupIndex] = _residueEntry(
        retained[0],
        exists: false,
        accessible: false,
        bytes: null,
        error: '路径不存在',
      );
      await _tap(tester, find.byKey(const ValueKey('pixiv-residue-reload')));
      expect(find.textContaining('当前：不存在'), findsOneWidget);
      expect(find.text('可导出 2 项'), findsOneWidget);
      expect(find.text('导出选中（0）'), findsOneWidget);
      final afterRefreshCheckbox = tester.widget<Checkbox>(
          find.byKey(const ValueKey('pixiv-residue-select-res-src-dup')));
      expect(afterRefreshCheckbox.onChanged, isNull);
      final afterRefreshSelected = tester.widget<FilledButton>(
          find.byKey(const ValueKey('pixiv-residue-export-selected')));
      expect(afterRefreshSelected.onPressed, isNull);
      expect(find.textContaining('当前：文件，可读'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('残留页空态/缺失/损坏报告；导出目的地被拒的错误在页内显示（不写、不崩溃）',
        (tester) async {
      final emptyReport = _report(
        mergeId: 'merge-residue-empty-001',
        partial: true,
        phase: MergePhase.stopped,
        retained: const <MergeRetainedItem>[],
      );
      final emptyService = _FakeResidueService(entries: const []);
      await _pump(
        tester,
        PixivLibraryMergeResiduePage(
          report: emptyReport,
          mergeId: emptyReport.mergeId,
          service: emptyService,
        ),
      );
      expect(find.textContaining('这次合并没有保留项'), findsOneWidget);
      expect(tester.takeException(), isNull);

      final dataDir = Directory(p.join(workspace.path, 'residue_missing_corrupt'))
        ..createSync(recursive: true);
      final options = PixivLibraryMergeOptions(dataPath: dataDir.path);
      await _pump(
        tester,
        PixivLibraryMergeResiduePage(
          key: UniqueKey(),
          mergeId: 'merge-residue-missing-001',
          options: options,
        ),
      );
      expect(find.text('无法查看保留项'), findsOneWidget);
      expect(find.textContaining('报告不存在（mergeId=merge-residue-missing-001）'),
          findsOneWidget);
      expect(tester.takeException(), isNull);

      const brokenId = 'merge-residue-broken-001';
      final brokenDir =
          Directory(p.join(dataDir.path, 'pixiv_library_merge', 'reports'))
            ..createSync(recursive: true);
      final brokenFile = File(p.join(brokenDir.path, '$brokenId.json'))
        ..writeAsStringSync('{ broken');
      await _pump(
        tester,
        PixivLibraryMergeResiduePage(
          key: UniqueKey(),
          mergeId: brokenId,
          options: options,
        ),
      );
      expect(find.textContaining('报告损坏，无法读取保留项'), findsOneWidget);
      expect(find.textContaining('未删除报告'), findsOneWidget);
      expect(find.textContaining(brokenFile.path), findsWidgets);
      expect(brokenFile.existsSync(), isTrue);
      expect(tester.takeException(), isNull);

      // 目的地拒绝（服务返回真实可读失败信息）→ 页内错误，不显示成功。
      const sourceRoot = '/virtual/源根';
      final retained = <MergeRetainedItem>[
        _retainedItem('res-reject',
            title: '源重复作品', sourcePath: '$sourceRoot/作品A.zip'),
      ];
      final report = _report(
        mergeId: 'merge-residue-reject-001',
        sourceRoot: sourceRoot,
        partial: true,
        phase: MergePhase.stopped,
        retained: retained,
      );
      final service = _FakeResidueService(
        entries: <PixivMergeResidueEntry>[_residueEntry(retained.single)],
        exportResult: const PixivMergeResidueExportResult(
          success: false,
          error: '不能在源根或目标库目录内导出（含其子目录）；请另选两个根之外的目录',
        ),
      );
      await _pump(
        tester,
        PixivLibraryMergeResiduePage(
          key: UniqueKey(),
          report: report,
          mergeId: report.mergeId,
          service: service,
          pickDirectory: (context, {initialPath}) async => sourceRoot,
        ),
      );
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-residue-export-all')));
      expect(service.exportCalls.single.destination, sourceRoot);
      expect(service.exportCalls.single.keys, isNull);
      expect(find.byKey(const ValueKey('pixiv-residue-export-error')),
          findsOneWidget);
      expect(find.textContaining('不能在源根或目标库目录内导出'), findsOneWidget);
      expect(find.textContaining('请另选两个根之外的目录'), findsOneWidget);
      expect(find.textContaining('导出完成：'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('G7 真实残留服务：只读校验、只读清单、导出安全边界', () {
    test('inspectReport：根内/越界/链接/缺失实时判定；listDirectory 只列直属且不跟随链接',
        () async {
      final caseDir =
          await Directory.systemTemp.createTemp('pk126_residue_inspect_');
      addTearDown(() async {
        try {
          await caseDir.delete(recursive: true);
        } catch (_) {}
      });
      final src = Directory(p.join(caseDir.path, '源根'))
        ..createSync(recursive: true);
      final tgt = Directory(p.join(caseDir.path, '目标库'))
        ..createSync(recursive: true);
      final outside = Directory(p.join(caseDir.path, '外部'))
        ..createSync(recursive: true);
      final srcFile = File(p.join(src.path, '作品A.zip'))
        ..writeAsBytesSync(List<int>.generate(2048, (i) => i % 251));
      final srcDir = Directory(p.join(src.path, '未引用目录'))..createSync();
      File(p.join(srcDir.path, '内层.txt')).writeAsStringSync('inner');
      final outsideFile = File(p.join(outside.path, '外部.txt'))
        ..writeAsStringSync('outside');
      final missingPath = p.join(src.path, '不存在.txt');
      final linkPath = p.join(src.path, '链接目录');
      await _createDirectoryLink(linkPath, outside.path);
      await _createDirectoryLink(p.join(srcDir.path, '内部链接'), outside.path);
      final targetFile = File(p.join(tgt.path, '目标未知.txt'))
        ..writeAsStringSync('target');

      final retained = <MergeRetainedItem>[
        _retainedItem('real-file',
            title: '作品A',
            workId: 'pixiv1',
            sourcePath: srcFile.path,
            isDirectory: false,
            bytes: 2048),
        _retainedItem('real-dir',
            kind: MergeRetainedKind.unknownEntry,
            reason: 'sourceUnknownEntryRetained',
            title: '未引用目录',
            sourcePath: srcDir.path,
            isDirectory: true,
            bytes: null),
        _retainedItem('real-missing',
            title: '缺失作品', sourcePath: missingPath, bytes: null),
        _retainedItem('real-outside',
            title: '越界项', sourcePath: outsideFile.path, exportable: false),
        _retainedItem('real-link',
            kind: MergeRetainedKind.unknownEntry,
            reason: 'sourceUnknownEntryRetained',
            title: '链接目录',
            sourcePath: linkPath,
            bytes: null),
        _retainedItem('real-target',
            side: MergeSide.target,
            kind: MergeRetainedKind.unknownEntry,
            reason: 'targetUnknownEntryRetained',
            title: '目标未知',
            targetPath: targetFile.path,
            exportable: false),
      ];
      final report = _report(
        mergeId: 'merge-residue-real-001',
        sourceRoot: src.path,
        targetRoot: tgt.path,
        partial: true,
        phase: MergePhase.stopped,
        retained: retained,
      );
      final service = PixivLibraryMergeResidueService();
      final entries = await service.inspectReport(report);
      expect(entries.length, 6);
      expect(entries[0].exists, isTrue);
      expect(entries[0].accessible, isTrue);
      expect(entries[0].isDirectory, isFalse);
      expect(entries[0].isLink, isFalse);
      expect(entries[0].invalidReportPath, isFalse);
      expect(entries[0].bytes, 2048);
      expect(entries[0].exportable, isTrue);
      expect(entries[1].exists, isTrue);
      expect(entries[1].isDirectory, isTrue);
      expect(entries[1].accessible, isTrue);
      expect(entries[1].exportable, isTrue);
      expect(entries[2].exists, isFalse);
      expect(entries[2].accessible, isFalse);
      expect(entries[2].exportable, isFalse);
      expect(entries[2].invalidReportPath, isFalse);
      expect(entries[3].invalidReportPath, isTrue);
      expect(entries[3].exportable, isFalse);
      expect(entries[3].error ?? '', contains('invalidReportPath'));
      expect(entries[4].isLink, isTrue);
      expect(entries[4].invalidReportPath, isTrue);
      expect(entries[4].accessible, isFalse);
      expect(entries[4].exportable, isFalse);
      expect(entries[4].error ?? '', contains('链接'));
      expect(entries[5].exists, isTrue);
      expect(entries[5].accessible, isTrue);
      expect(entries[5].exportable, isFalse,
          reason: '目标侧保留项只读，不可导出');

      // 只读目录清单：直属项 + 链接不跟随。
      final listing = await service.listDirectory(
        report: report,
        side: MergeSide.source,
        path: srcDir.path,
      );
      expect(listing.error, isNull);
      final names = listing.entries.map((entry) => entry.name).toSet();
      expect(names, containsAll(<String>['内层.txt', '内部链接']));
      final inner =
          listing.entries.firstWhere((entry) => entry.name == '内层.txt');
      expect(inner.isDirectory, isFalse);
      expect(inner.accessible, isTrue);
      expect(inner.bytes, 5);
      final link =
          listing.entries.firstWhere((entry) => entry.name == '内部链接');
      expect(link.isLink, isTrue);
      expect(link.accessible, isFalse);
      expect(link.error ?? '', contains('链接'));

      final badListing = await service.listDirectory(
        report: report,
        side: MergeSide.source,
        path: outside.path,
      );
      expect(badListing.entries, isEmpty);
      expect(badListing.error, isNotNull);
      final missingListing = await service.listDirectory(
        report: report,
        side: MergeSide.source,
        path: missingPath,
      );
      expect(missingListing.entries, isEmpty);
      expect(missingListing.error, isNotNull);
      final fileListing = await service.listDirectory(
        report: report,
        side: MergeSide.source,
        path: srcFile.path,
      );
      expect(fileListing.error, isNotNull);

      // 报告写 accessible=true，但文件此时已删除 → 当前实测覆盖报告快照（不写回报告）。
      srcFile.deleteSync();
      final after = await service.inspectRetainedItem(report, retained[0]);
      expect(after.exists, isFalse);
      expect(after.accessible, isFalse);
      expect(after.exportable, isFalse);
      expect(retained[0].sourceAccessible, isTrue,
          reason: '只读核对不回写报告/不修改报告对象');
    });

    test('export：选中/全部源侧复制成功，层级/空目录/sha 一致；源目标不变；目标侧不导出；会话唯一',
        () async {
      final caseDir =
          await Directory.systemTemp.createTemp('pk126_residue_export_');
      addTearDown(() async {
        try {
          await caseDir.delete(recursive: true);
        } catch (_) {}
      });
      final src = Directory(p.join(caseDir.path, '源根'))
        ..createSync(recursive: true);
      final tgt = Directory(p.join(caseDir.path, '目标库'))
        ..createSync(recursive: true);
      final dest = Directory(p.join(caseDir.path, '导出目的地'))
        ..createSync(recursive: true);
      final srcFile = File(p.join(src.path, '作品A.zip'))
        ..writeAsBytesSync(List<int>.generate(2048, (i) => (i * 7) % 251));
      final srcDir = Directory(p.join(src.path, '未引用目录'))..createSync();
      final nested = Directory(p.join(srcDir.path, '子目录'))..createSync();
      File(p.join(nested.path, '内层.txt')).writeAsStringSync('inner-content');
      Directory(p.join(srcDir.path, '空子目录')).createSync();
      final targetKeep = File(p.join(tgt.path, '目标已有.txt'))
        ..writeAsStringSync('target-keep');
      final targetUnknown = File(p.join(tgt.path, '目标未知.txt'))
        ..writeAsStringSync('target-unknown');
      final retained = <MergeRetainedItem>[
        _retainedItem('src-file',
            title: '作品A',
            workId: 'pixiv1',
            sourcePath: srcFile.path,
            bytes: 2048),
        _retainedItem('src-dir',
            kind: MergeRetainedKind.unknownEntry,
            reason: 'sourceUnknownEntryRetained',
            title: '未引用目录',
            sourcePath: srcDir.path,
            isDirectory: true,
            bytes: null),
        _retainedItem('target-keep',
            side: MergeSide.target,
            kind: MergeRetainedKind.nonPixivRow,
            reason: 'targetNonPixivRowRetained',
            title: '目标已有',
            targetPath: targetKeep.path,
            exportable: false),
        _retainedItem('target-unknown',
            side: MergeSide.target,
            kind: MergeRetainedKind.unknownEntry,
            reason: 'targetUnknownEntryRetained',
            title: '目标未知',
            targetPath: targetUnknown.path,
            exportable: false),
      ];
      final report = _report(
        mergeId: 'merge-residue-real-002',
        sourceRoot: src.path,
        targetRoot: tgt.path,
        partial: true,
        phase: MergePhase.stopped,
        retained: retained,
      );
      final service = PixivLibraryMergeResidueService();
      final srcBefore = _treeFingerprint(src);
      final tgtBefore = _treeFingerprint(tgt);
      final res = await service.export(
        report: report,
        destinationDirectory: dest.path,
        retainedKeys: <String>{'src-file', 'src-dir'},
      );
      expect(res.success, isTrue, reason: res.error);
      expect(res.items.length, 2);
      expect(res.items.every((item) => item.success), isTrue,
          reason: res.items.map((item) => item.error).join(' / '));
      expect(res.sessionDirectory, isNotNull);
      final session = Directory(res.sessionDirectory!);
      expect(p.isWithin(dest.path, session.path), isTrue);
      expect(p.basename(session.path).startsWith('pixiv_merge_residue_'), isTrue);
      expect(res.manifestPath, isNotNull);
      expect(File(res.manifestPath!).existsSync(), isTrue);
      final manifest =
          jsonDecode(File(res.manifestPath!).readAsStringSync()) as Map;
      expect(manifest['mergeId'], report.mergeId);
      expect(manifest['mode'], 'selected');
      expect(manifest['writableCheck'], 'passed');
      expect(manifest['destinationCheck'], 'passed');
      expect(manifest['destination'],
          Directory(dest.path).resolveSymbolicLinksSync());
      expect((manifest['items'] as List).length, 2);
      expect(manifest['successCount'], 2);
      expect(manifest['failureCount'], 0);

      final exportedFile = File(p.join(session.path, '作品A.zip'));
      expect(exportedFile.existsSync(), isTrue);
      expect(exportedFile.readAsBytesSync(), srcFile.readAsBytesSync());
      expect(
        File(p.join(session.path, '未引用目录', '子目录', '内层.txt'))
            .readAsStringSync(),
        'inner-content',
      );
      expect(Directory(p.join(session.path, '未引用目录', '空子目录')).existsSync(),
          isTrue);
      expect(_treeFingerprint(src), srcBefore,
          reason: '导出不删/改源，目录结构字节保持一致');
      expect(_treeFingerprint(tgt), tgtBefore,
          reason: '导出不改目标库已有内容');
      expect(
        dest
            .listSync()
            .map((e) => p.basename(e.path))
            .where((name) => name.startsWith('.pixiv_merge_export_probe_'))
            .toList(),
        isEmpty,
      );

      // 导出全部（null）→ 不传目标侧；新会话目录；旧会话不受影响。
      final allRes = await service.export(
        report: report,
        destinationDirectory: dest.path,
      );
      expect(allRes.success, isTrue, reason: allRes.error);
      expect(allRes.sessionDirectory, isNot(res.sessionDirectory));
      expect(allRes.items.every((item) => item.success), isTrue);
      expect(allRes.items.map((item) => item.retainedKey).toSet(),
          <String>{'src-file', 'src-dir'});
      final allSession = Directory(allRes.sessionDirectory!);
      final allTopNames = allSession
          .listSync()
          .map((entry) => p.basename(entry.path))
          .toSet();
      expect(allTopNames.contains('目标未知.txt'), isFalse);
      expect(allTopNames.contains('目标已有.txt'), isFalse);
      expect(allTopNames, containsAll(<String>['作品A.zip', '未引用目录']));
      expect(exportedFile.readAsBytesSync(), srcFile.readAsBytesSync(),
          reason: '第二次导出不得覆盖第一次会话');
      expect(_treeFingerprint(src), srcBefore);
      expect(_treeFingerprint(tgt), tgtBefore);
    });

    test('export 父子重叠的保留项：父目录先复制，子文件不重复复制但成功映射', () async {
      final caseDir =
          await Directory.systemTemp.createTemp('pk126_residue_dedupe_');
      addTearDown(() async {
        try {
          await caseDir.delete(recursive: true);
        } catch (_) {}
      });
      final src = Directory(p.join(caseDir.path, '源根'))
        ..createSync(recursive: true);
      final tgt = Directory(p.join(caseDir.path, '目标库'))
        ..createSync(recursive: true);
      final dest = Directory(p.join(caseDir.path, '导出目的地'))
        ..createSync(recursive: true);
      final dir = Directory(p.join(src.path, '未知目录'))..createSync();
      final inner = File(p.join(dir.path, '内层.txt'))
        ..writeAsStringSync('inner-once');
      final retained = <MergeRetainedItem>[
        _retainedItem('parent-dir',
            kind: MergeRetainedKind.unknownEntry,
            reason: 'sourceUnknownEntryRetained',
            title: '未知目录',
            sourcePath: dir.path,
            isDirectory: true,
            bytes: null),
        _retainedItem('child-file',
            kind: MergeRetainedKind.duplicate,
            reason: 'duplicateInTarget',
            title: '内层文件',
            sourcePath: inner.path,
            isDirectory: false,
            bytes: 10),
      ];
      final report = _report(
        mergeId: 'merge-residue-real-dedupe',
        sourceRoot: src.path,
        targetRoot: tgt.path,
        partial: true,
        phase: MergePhase.stopped,
        retained: retained,
      );
      final service = PixivLibraryMergeResidueService();
      final res = await service.export(
        report: report,
        destinationDirectory: dest.path,
        retainedKeys: const <String>{'parent-dir', 'child-file'},
      );
      expect(res.success, isTrue, reason: res.error);
      expect(res.items.length, 2);
      expect(res.items.every((item) => item.success), isTrue);
      final parent =
          res.items.firstWhere((item) => item.retainedKey == 'parent-dir');
      final child =
          res.items.firstWhere((item) => item.retainedKey == 'child-file');
      expect(parent.deduplicated, isFalse);
      expect(child.deduplicated, isTrue,
          reason: '子文件被父目录覆盖，不应重复复制/覆盖');
      expect(child.targetPath, p.join(parent.targetPath!, '内层.txt'));
      expect(File(child.targetPath!).readAsStringSync(), 'inner-once');
      expect(File(p.join(parent.targetPath!, '内层.txt')).existsSync(), isTrue);
      expect(inner.readAsStringSync(), 'inner-once');
    });

    test('export 目的地拒绝：根本身/子目录/嵌套/链接进根内均失败且零写入，不调用可写探针；根外父目录允许',
        () async {
      final caseDir =
          await Directory.systemTemp.createTemp('pk126_residue_reject_');
      addTearDown(() async {
        try {
          await caseDir.delete(recursive: true);
        } catch (_) {}
      });
      final src = Directory(p.join(caseDir.path, '源根'))
        ..createSync(recursive: true);
      final tgt = Directory(p.join(caseDir.path, '目标库'))
        ..createSync(recursive: true);
      Directory(p.join(tgt.path, 'sub')).createSync();
      Directory(p.join(src.path, 'sub', 'nested')).createSync(recursive: true);
      final srcFile = File(p.join(src.path, '作品A.zip'))
        ..writeAsStringSync('export-me');
      final linkToSrc = p.join(caseDir.path, '链接到源根');
      final linkToSub = p.join(caseDir.path, '链接到源子目录');
      await _createDirectoryLink(linkToSrc, src.path);
      await _createDirectoryLink(linkToSub, p.join(src.path, 'sub'));
      final retained = <MergeRetainedItem>[
        _retainedItem('src-file', title: '作品A', sourcePath: srcFile.path),
      ];
      final report = _report(
        mergeId: 'merge-residue-real-003',
        sourceRoot: src.path,
        targetRoot: tgt.path,
        partial: true,
        phase: MergePhase.stopped,
        retained: retained,
      );
      var probeCalls = 0;
      final service = PixivLibraryMergeResidueService(
        writableProbe: (directory) async {
          probeCalls++;
          return true;
        },
      );
      final srcBefore = _treeFingerprint(src);
      final tgtBefore = _treeFingerprint(tgt);
      final caseBefore = _treeFingerprint(caseDir);
      final existingCandidates = <String>[
        src.path,
        p.join(src.path, 'sub'),
        p.join(src.path, 'sub', 'nested'),
        tgt.path,
        p.join(tgt.path, 'sub'),
        linkToSrc,
        linkToSub,
      ];
      for (final candidate in existingCandidates) {
        final res = await service.export(
          report: report,
          destinationDirectory: candidate,
          retainedKeys: const <String>{'src-file'},
        );
        expect(res.success, isFalse, reason: candidate);
        expect(res.error ?? '', contains('另选'),
            reason: '$candidate：根内目的地必须提示另选');
        expect(res.sessionDirectory, isNull);
        expect(res.items, isEmpty);
      }
      // 根内不存在目录 → 失败（在创建任何会话前）。
      final nonexistent = await service.export(
        report: report,
        destinationDirectory: p.join(src.path, '不存在的目录'),
        retainedKeys: const <String>{'src-file'},
      );
      expect(nonexistent.success, isFalse);
      expect(nonexistent.sessionDirectory, isNull);
      expect(probeCalls, 0, reason: '目的地校验必须先于可写探针/创建会话');
      expect(_treeFingerprint(src), srcBefore);
      expect(_treeFingerprint(tgt), tgtBefore);
      expect(_treeFingerprint(caseDir), caseBefore,
          reason: '所有被拒目的地都零写入（含符号链接目录）');

      // 两个根的父目录（根外）允许。
      final parentRes = await service.export(
        report: report,
        destinationDirectory: caseDir.path,
        retainedKeys: const <String>{'src-file'},
      );
      expect(parentRes.success, isTrue, reason: parentRes.error);
      expect(parentRes.sessionDirectory, isNotNull);
      expect(p.isWithin(caseDir.path, parentRes.sessionDirectory!), isTrue);
      expect(File(p.join(parentRes.sessionDirectory!, '作品A.zip')).readAsStringSync(),
          'export-me');
      expect(srcFile.existsSync(), isTrue);
      expect(probeCalls, 1);
    });

    test('export：目标不可写 → 失败无残留；同名外部占用 → 不覆盖外部、该项失败；目标侧/缺失项不导出',
        () async {
      final caseDir =
          await Directory.systemTemp.createTemp('pk126_residue_fail_');
      addTearDown(() async {
        try {
          await caseDir.delete(recursive: true);
        } catch (_) {}
      });
      final src = Directory(p.join(caseDir.path, '源根'))
        ..createSync(recursive: true);
      final tgt = Directory(p.join(caseDir.path, '目标库'))
        ..createSync(recursive: true);
      final dest = Directory(p.join(caseDir.path, '导出目的地'))
        ..createSync(recursive: true);
      final srcFile = File(p.join(src.path, '作品A.zip'))
        ..writeAsStringSync('source-original');
      final targetKeep = File(p.join(tgt.path, '目标已有.txt'))
        ..writeAsStringSync('target-keep');
      final missingPath = p.join(src.path, '缺失.txt');
      final retained = <MergeRetainedItem>[
        _retainedItem('src-file', title: '作品A', sourcePath: srcFile.path),
        _retainedItem('src-missing',
            title: '缺失作品', sourcePath: missingPath, bytes: null),
        _retainedItem('target-keep',
            side: MergeSide.target,
            kind: MergeRetainedKind.unknownEntry,
            reason: 'targetUnknownEntryRetained',
            title: '目标已有',
            targetPath: targetKeep.path,
            exportable: false),
      ];
      final report = _report(
        mergeId: 'merge-residue-real-004',
        sourceRoot: src.path,
        targetRoot: tgt.path,
        partial: true,
        phase: MergePhase.stopped,
        retained: retained,
      );
      final destBefore = _treeFingerprint(dest);
      final srcBefore = _treeFingerprint(src);
      final tgtBefore = _treeFingerprint(tgt);

      final unwritableService = PixivLibraryMergeResidueService(
        writableProbe: (directory) async => false,
      );
      final unwritable = await unwritableService.export(
        report: report,
        destinationDirectory: dest.path,
        retainedKeys: const <String>{'src-file'},
      );
      expect(unwritable.success, isFalse);
      expect(unwritable.error ?? '', contains('不可写'));
      expect(unwritable.sessionDirectory, isNull);
      expect(_treeFingerprint(dest), destBefore,
          reason: '目标不可写不应创建任何会话目录/文件/manifest');
      expect(srcFile.readAsStringSync(), 'source-original');

      // 会话内同名文件被外部先占用：独占创建失败 → 该项失败，外部内容不变。
      final normalService = PixivLibraryMergeResidueService(
        debugBeforeFileCreate: (targetPath) {
          if (p.basename(targetPath) == '作品A.zip') {
            File(targetPath).writeAsStringSync('EXTERNAL-FILE');
          }
        },
      );
      final conflict = await normalService.export(
        report: report,
        destinationDirectory: dest.path,
        retainedKeys: const <String>{'src-file'},
      );
      expect(conflict.success, isTrue, reason: conflict.error);
      expect(conflict.items.length, 1);
      expect(conflict.items.single.success, isFalse);
      expect(conflict.items.single.error, isNotNull);
      expect(File(conflict.items.single.targetPath!).readAsStringSync(),
          'EXTERNAL-FILE', reason: '不得覆盖外部占用的同名文件');
      expect(srcFile.readAsStringSync(), 'source-original');
      expect(_treeFingerprint(tgt), tgtBefore);

      // 目标侧 key 明确选中：逐项失败，不复制到目标侧/导出会话。
      final targetResult = await normalService.export(
        report: report,
        destinationDirectory: dest.path,
        retainedKeys: const <String>{'target-keep'},
      );
      expect(targetResult.items.single.success, isFalse);
      expect(targetResult.items.single.error ?? '', contains('目标侧'));
      expect(targetResult.success, isTrue);
      final targetSession = Directory(targetResult.sessionDirectory!);
      expect(
        targetSession
            .listSync(recursive: true)
            .where((entity) => p.basename(entity.path) == '目标已有.txt'),
        isEmpty,
      );

      // 缺失/不可读源项：逐项失败，无源变更。
      final missingResult = await normalService.export(
        report: report,
        destinationDirectory: dest.path,
        retainedKeys: const <String>{'src-missing'},
      );
      expect(missingResult.success, isTrue);
      expect(missingResult.items.single.success, isFalse);
      expect(missingResult.items.single.error ?? '', contains('不存在'));
      expect(srcFile.readAsStringSync(), 'source-original');
      expect(_treeFingerprint(src), srcBefore);
    });

    test('真实放弃 API：仅清自有 journal/.part；targetWritesStarted/owned 证据/probe 存在时拒绝且保留现场',
        () async {
      final caseDir =
          await Directory.systemTemp.createTemp('pk126_residue_abandon_');
      addTearDown(() async {
        try {
          await caseDir.delete(recursive: true);
        } catch (_) {}
      });
      final dataDir = Directory(p.join(caseDir.path, 'data'))
        ..createSync(recursive: true);
      final src = Directory(p.join(caseDir.path, '源根'))..createSync();
      final tgt = Directory(p.join(caseDir.path, '目标库'))..createSync();
      final srcKeep = File(p.join(src.path, '源保留.txt'))
        ..writeAsStringSync('source-keep');
      final tgtKeep = File(p.join(tgt.path, '目标保留.txt'))
        ..writeAsStringSync('target-keep');
      final store = MergeJournalStore.forDataPath(dataDir.path);
      const mergeId = 'merge-abandon-real-001';
      Future<void> writeJournal(MergeJournal journal) async {
        final file = File(store.journalPath);
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(jsonEncode(journal.toJson()));
      }

      await writeJournal(_journal(
        mergeId: mergeId,
        sourceRoot: src.path,
        targetRoot: tgt.path,
        phase: MergePhase.prepared,
        targetWritesStarted: false,
      ));
      final part = File(store.journalPartPath)
        ..writeAsStringSync('own-part-file');
      final reportPart =
          File(p.join(store.reportsDirPath, '$mergeId.json.part'))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('own-report-part');
      final options = PixivLibraryMergeOptions(dataPath: dataDir.path);
      final abandoned = await abandonPixivLibraryMergeBeforeTargetWrite(
        options: options,
      );
      expect(abandoned, isTrue);
      expect(File(store.journalPath).existsSync(), isFalse);
      expect(part.existsSync(), isFalse);
      expect(reportPart.existsSync(), isFalse);
      expect(srcKeep.readAsStringSync(), 'source-keep');
      expect(tgtKeep.readAsStringSync(), 'target-keep');
      expect(src.listSync().length, 1);
      expect(tgt.listSync().length, 1);
      expect(hasPendingPixivLibraryMerge(options: options), isFalse);
      expect(
        await abandonPixivLibraryMergeBeforeTargetWrite(options: options),
        isFalse,
        reason: '无 journal 时幂等返回 false，不写盘',
      );

      // targetWritesStarted=true：越窗拒绝且保留现场。
      await writeJournal(_journal(
        mergeId: mergeId,
        sourceRoot: src.path,
        targetRoot: tgt.path,
        phase: MergePhase.probing,
        targetWritesStarted: true,
      ));
      await expectLater(
        abandonPixivLibraryMergeBeforeTargetWrite(options: options),
        throwsA(isA<StateError>()),
      );
      expect(File(store.journalPath).existsSync(), isTrue);
      expect(srcKeep.readAsStringSync(), 'source-keep');
      expect(tgtKeep.readAsStringSync(), 'target-keep');

      // probe 已登记（即使 targetWritesStarted 被篡改为 false）→ 拒绝。
      await writeJournal(_journal(
        mergeId: mergeId,
        sourceRoot: src.path,
        targetRoot: tgt.path,
        phase: MergePhase.prepared,
        targetWritesStarted: false,
        ownedPaths: <String, Object?>{
          'probes': <String>['${tgt.path}/.pixiv_merge_probe_$mergeId'],
        },
      ));
      await expectLater(
        abandonPixivLibraryMergeBeforeTargetWrite(options: options),
        throwsA(isA<StateError>()),
      );
      expect(File(store.journalPath).existsSync(), isTrue);

      // 磁盘上存在该 merge 的 probe 文件：同样拒绝（不凭 UI 标志）。
      await writeJournal(_journal(
        mergeId: mergeId,
        sourceRoot: src.path,
        targetRoot: tgt.path,
        phase: MergePhase.prepared,
        targetWritesStarted: false,
      ));
      final probeFile = File(p.join(src.path, '.pixiv_merge_probe_$mergeId'))
        ..writeAsStringSync('probe');
      await expectLater(
        abandonPixivLibraryMergeBeforeTargetWrite(options: options),
        throwsA(isA<StateError>()),
      );
      expect(File(store.journalPath).existsSync(), isTrue);
      expect(probeFile.existsSync(), isTrue,
          reason: '放弃被拒时也不能删除 probe/源文件');
      probeFile.deleteSync();
      expect(srcKeep.readAsStringSync(), 'source-keep');
      expect(tgtKeep.readAsStringSync(), 'target-keep');
    });
  });

  group('G8 图片收藏写入被拒提示', () {
    testWidgets('屏障 busy 时删除图片收藏给可读提示而非崩溃；屏障释放后原流程仍可删',
        (tester) async {
      final primary = sqlite3.sqlite3.openInMemory();
      final manager = HistoryManager.withDatabasesForTesting(primary);
      final savedCache = HistoryManager.cache;
      HistoryManager.cache = manager;
      final oldView = appdata.settings[imageFavoritesLibraryViewSettingIndex];
      appdata.settings[imageFavoritesLibraryViewSettingIndex] = 'local';
      addTearDown(() {
        HistoryWriteBarrier.instance.resetForTest();
        HistoryManager.cache = savedCache;
        appdata.settings[imageFavoritesLibraryViewSettingIndex] = oldView;
        primary.dispose();
      });
      const favorite = ImageFavorite(
        'merge-blocked-image',
        '/virtual/image.png',
        '合并中图片收藏',
        1,
        2,
        <String, dynamic>{
          'sourceKey': 'local_album',
          'downloadId': 'local_album::merge-blocked-image',
          'eps': <String>[],
        },
      );
      ImageFavoriteManager.add(favorite);
      expect(ImageFavoriteManager.exist('merge-blocked-image', 1, 2), isTrue);
      HistoryWriteBarrier.instance.arm('merge-ui-image-favorite-test');

      await _pump(tester, const ImageFavoritesPage(), settle: false);
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.byType(ImageFavoriteTile), findsOneWidget);
      expect(find.text('合并中图片收藏'), findsOneWidget);

      await tester.longPress(find.byType(ImageFavoriteTile));
      await tester.pumpAndSettle();
      expect(find.text('要删除这个图片收藏吗？'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();
      expect(
          find.byKey(const ValueKey('image-favorite-history-write-blocked')),
          findsOneWidget);
      expect(find.text('暂时不能修改图片收藏'), findsOneWidget);
      expect(find.textContaining('Pixiv 库合并/历史写屏障进行中，暂时不能修改图片收藏'),
          findsOneWidget);
      expect(find.textContaining('请完成或恢复合并后再试'), findsOneWidget);
      expect(ImageFavoriteManager.exist('merge-blocked-image', 1, 2), isTrue,
          reason: '写入被拒时收藏必须保留，不能静默丢失');
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();
      expect(
          find.byKey(const ValueKey('image-favorite-history-write-blocked')),
          findsNothing);

      // 屏障释放后原删除逻辑照旧（不是把按钮永久禁用）。
      HistoryWriteBarrier.instance.resetForTest();
      await tester.longPress(find.byType(ImageFavoriteTile));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();
      expect(ImageFavoriteManager.exist('merge-blocked-image', 1, 2), isFalse);
      expect(find.byType(ImageFavoriteTile), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  });

  group('G9 窄屏 / 大字号（320 宽，textScaler 2.0）', () {
    testWidgets('合并页：预检→确认→运行→终态无溢出，关键按钮可命中', (tester) async {
      final obs = _FakeTaskObservation();
      final startCompleter = Completer<PixivLibraryMergeResult>();
      const longTitle = '一个非常非常长的作品标题用于验证窄屏大字号下不会发生横向溢出与遮挡';
      const sourceRoot = '/virtual/a/很长的源根路径/下载目录';
      const targetRoot = '/virtual/b/很长的目标库路径/已有库';
      final pre = _preflight(
        source: sourceRoot,
        target: targetRoot,
        items: <MergeItemPlan>[
          _planItem('pixiv1',
              title: longTitle,
              sourcePath: '$sourceRoot/$longTitle'),
        ],
        retained: <MergeRetainedItem>[
          _retainedItem('long-retained',
              title: longTitle, sourcePath: '$sourceRoot/$longTitle'),
        ],
        space: const MergeSpaceEstimate(
          requiredBytes: 123456789,
          availableBytes: 987654321,
          sufficient: true,
          unknown: false,
        ),
      );
      final deps = _fakeDeps(
        source: sourceRoot,
        roots: <String>[sourceRoot, targetRoot],
        observation: obs,
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async =>
            pre,
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) {
          obs.setRunning(
            kPixivLibraryMergeTaskKind,
            const MigrationProgress(
              stage: 'items',
              completed: 1,
              total: 3,
              currentEntry: longTitle,
              processedBytes: 1234567,
              totalBytes: 9876543,
            ),
          );
          return startCompleter.future;
        },
        stop: ([String? mergeId]) async => true,
      );
      await _pump(
        tester,
        PixivLibraryMergePage(dependencies: deps),
        size: const Size(320, 640),
        textScale: 2.0,
      );
      expect(tester.takeException(), isNull);

      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('pixiv-merge-start')), findsOneWidget);
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      expect(find.byKey(const ValueKey('pixiv-merge-confirm-dialog')),
          findsOneWidget);
      expect(tester.takeException(), isNull);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-confirm-start')),
          settle: false);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('正在合并（后台运行）'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-stop')),
          settle: false);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('已请求停止'), findsWidgets);
      expect(tester.takeException(), isNull);

      final report = _report(
        mergeId: _kMergeId,
        sourceRoot: sourceRoot,
        targetRoot: targetRoot,
        items: <MergeItemPlan>[
          _planItem('pixiv1',
              state: MergeItemState.success,
              title: longTitle,
              sourcePath: '$sourceRoot/$longTitle'),
        ],
        retained: <MergeRetainedItem>[
          _retainedItem('long-retained',
              title: longTitle, sourcePath: '$sourceRoot/$longTitle'),
        ],
      );
      obs.clearTask();
      startCompleter.complete(PixivLibraryMergeResult(
        mergeId: _kMergeId,
        success: true,
        report: report,
      ));
      await tester.pumpAndSettle();
      expect(find.text('合并成功'), findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-view-report')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('pixiv-merge-view-residue')),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('报告详情与残留页：长标题/长路径/筛选/按钮无溢出，入口可点', (tester) async {
      const longTitle = '一个非常非常长的作品标题用于验证窄屏大字号下不会发生横向溢出与遮挡';
      const sourceRoot = '/virtual/a/很长的源根路径/下载目录';
      const targetRoot = '/virtual/b/很长的目标库路径/已有库';
      final retained = <MergeRetainedItem>[
        _retainedItem('long-dup',
            title: longTitle,
            workId: 'pixiv999999999',
            folder: '一个很长的源文件夹名字用于测试宽度',
            sourcePath: '$sourceRoot/$longTitle',
            itemKey: 'root|long'),
        _retainedItem('long-target',
            side: MergeSide.target,
            kind: MergeRetainedKind.unknownEntry,
            reason: 'targetUnknownEntryRetained',
            title: longTitle,
            workId: null,
            folder: '一个很长的目标文件夹名字用于测试宽度',
            targetPath: '$targetRoot/一个很长的目标未知文件名字.txt',
            exportable: false),
      ];
      final report = _report(
        mergeId: 'merge-narrow-report-001',
        sourceRoot: sourceRoot,
        targetRoot: targetRoot,
        items: <MergeItemPlan>[
          _planItem('long',
              state: MergeItemState.duplicate,
              title: longTitle,
              reason: 'duplicateInTarget',
              sourcePath: '$sourceRoot/$longTitle',
              targetPath: '$targetRoot/$longTitle',
              itemKey: 'root|long'),
        ],
        retained: retained,
      );
      final fakeService = _FakeResidueService(entries: <PixivMergeResidueEntry>[
        for (final item in retained) _residueEntry(item),
      ]);
      await _pump(
        tester,
        PixivLibraryMergeReportDetailPage(
          report: report,
          options: const PixivLibraryMergeOptions(),
          residueService: fakeService,
        ),
        size: const Size(320, 640),
        textScale: 2.0,
      );
      expect(tester.takeException(), isNull);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-report-status-duplicate')));
      expect(find.byKey(const ValueKey('pixiv-report-item-root|long')),
          findsOneWidget);
      expect(tester.takeException(), isNull);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-report-open-residue')));
      await tester.pumpAndSettle();
      expect(find.byType(PixivLibraryMergeResiduePage), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('pixiv-residue-export-all')),
          findsOneWidget);
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-residue-select-long-dup')));
      expect(tester.takeException(), isNull);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(PixivLibraryMergeReportDetailPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('G10 真实任务壳进度实时刷新（默认 PixivLibraryMergeControllerObservation）', () {
    void expectProgressBar(WidgetTester tester, double expected) {
      final bar = tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator));
      expect(bar.value, closeTo(expected, 0.0001));
    }

    List<MergeItemPlan> sevenPlanItems() => <MergeItemPlan>[
          for (var i = 1; i <= 7; i++)
            _planItem('pixiv$i', sourcePath: '/virtual/源根/作品$i'),
        ];

    List<MergeItemPlan> sevenSuccessItems() => <MergeItemPlan>[
          for (var i = 1; i <= 7; i++)
            _planItem('pixiv$i',
                state: MergeItemState.success,
                sourcePath: '/virtual/源根/作品$i'),
        ];

    testWidgets('真实 MigrationTaskController：mounted 后 preparing→items→7/7 每条 report 都刷新页面；start 仍未完成',
        (tester) async {
      final startCompleter = Completer<PixivLibraryMergeResult>();
      MigrationTaskHandle? handle;
      final deps = _fakeDeps(
        source: '/virtual/源根',
        roots: <String>['/virtual/源根', '/virtual/目标库'],
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async =>
            _preflight(
                source: '/virtual/源根',
                target: '/virtual/目标库',
                items: sevenPlanItems()),
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) {
          handle = MigrationTaskController.instance.begin(
            kind: kPixivLibraryMergeTaskKind,
            source: from,
            target: to,
            total: 7,
            unit: MigrationUnit.items,
          );
          return startCompleter.future;
        },
        stop: ([String? mergeId]) async => true,
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-confirm-start')),
          settle: false);
      await tester.pump(const Duration(milliseconds: 100));
      expect(handle, isNotNull);
      expect(MigrationTaskController.instance.current?.kind,
          kPixivLibraryMergeTaskKind);
      expect(find.text('正在合并（后台运行）'), findsOneWidget);
      // begin 快照：stage='start'、total=7、bytes=0（用户看到的冻结帧）。
      expect(find.text('阶段：正在准备'), findsOneWidget);
      expect(find.text('已完成 0/7 项'), findsOneWidget);
      expect(find.textContaining('总量未知'), findsWidgets);

      handle!.report(
        stage: 'preparing',
        completed: 0,
        total: 7,
        processedBytes: 0,
        totalBytes: 7 * 1024,
        unit: MigrationUnit.items,
      );
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('阶段：准备合并'), findsOneWidget);
      expect(find.text('已完成 0/7 项'), findsOneWidget);
      expect(find.textContaining('已处理 0 B / 7.0 KiB'), findsOneWidget);
      expectProgressBar(tester, 0);

      handle!.report(
        stage: 'items',
        completed: 1,
        total: 7,
        currentEntry: '作品B',
        processedBytes: 1024,
        totalBytes: 7 * 1024,
        unit: MigrationUnit.items,
      );
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('阶段：迁移作品（复制校验 → 登记 → 清理源）'), findsOneWidget);
      expect(find.text('已完成 1/7 项'), findsOneWidget);
      expect(find.text('当前作品：作品B'), findsOneWidget);
      expect(find.textContaining('已处理 1.0 KiB / 7.0 KiB'), findsOneWidget);
      expectProgressBar(tester, 1 / 7);

      handle!.report(
        stage: 'items',
        completed: 3,
        total: 7,
        currentEntry: '作品D',
        processedBytes: 3 * 1024,
        totalBytes: 7 * 1024,
      );
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('已完成 3/7 项'), findsOneWidget);
      expect(find.text('当前作品：作品D'), findsOneWidget);
      expect(find.textContaining('已处理 3.0 KiB / 7.0 KiB'), findsOneWidget);
      expectProgressBar(tester, 3 / 7);

      handle!.report(
        stage: 'history',
        completed: 7,
        total: 7,
        currentEntry: '',
        processedBytes: 7 * 1024,
        totalBytes: 7 * 1024,
      );
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('阶段：继承本地阅读进度'), findsOneWidget);
      expect(find.text('已完成 7/7 项'), findsOneWidget);
      expect(find.textContaining('已处理 7.0 KiB / 7.0 KiB'), findsOneWidget);
      expectProgressBar(tester, 1);
      expect(find.textContaining('%'), findsNothing);
      // 通知读同一 controller.progress：应为 7/7，页面文本也与之一致。
      expect(MigrationTaskController.instance.progress!.completed, 7);
      expect(MigrationTaskController.instance.progress!.total, 7);
      expect(MigrationTaskController.instance.progress!.stage, 'history');
      expect(startCompleter.isCompleted, isFalse,
          reason: 'start Future 尚未完成时页面也必须持续显示真实进度');
      expect(MigrationTaskController.instance.current?.kind,
          kPixivLibraryMergeTaskKind);

      // finish + start 结果：应正确切回成功终态。
      handle!.finish(completed: true);
      startCompleter.complete(PixivLibraryMergeResult(
        mergeId: _kMergeId,
        success: true,
        report: _report(
          mergeId: _kMergeId,
          sourceRoot: '/virtual/源根',
          targetRoot: '/virtual/目标库',
          items: sevenSuccessItems(),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('合并成功'), findsOneWidget);
      expect(find.textContaining('当前下载根：/virtual/目标库'), findsOneWidget);
      expect(find.text('正在合并（后台运行）'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('重进运行中的真实 controller 任务：1/7→3/7→7/7 继续刷新；dispose 旧页后不报 setState',
        (tester) async {
      final startCompleter = Completer<PixivLibraryMergeResult>();
      MigrationTaskHandle? handle;
      final deps = _fakeDeps(
        source: '/virtual/源根',
        roots: <String>['/virtual/源根', '/virtual/目标库'],
        preflight: ({
          required String from,
          required String to,
          PixivLibraryMergeOptions? options,
        }) async =>
            _preflight(
                source: '/virtual/源根',
                target: '/virtual/目标库',
                items: sevenPlanItems()),
        start: ({
          required String from,
          required String to,
          String? expectedFingerprint,
          PixivLibraryMergeOptions? options,
        }) {
          handle = MigrationTaskController.instance.begin(
            kind: kPixivLibraryMergeTaskKind,
            source: from,
            target: to,
            total: 7,
            unit: MigrationUnit.items,
          );
          return startCompleter.future;
        },
        stop: ([String? mergeId]) async => true,
      );
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-quick-root-0')));
      await _tap(tester, find.byKey(const ValueKey('pixiv-merge-start')));
      await _tap(tester,
          find.byKey(const ValueKey('pixiv-merge-confirm-start')),
          settle: false);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('正在合并（后台运行）'), findsOneWidget);
      handle!.report(
        stage: 'items',
        completed: 1,
        total: 7,
        currentEntry: '重进前作品',
        processedBytes: 1024,
        totalBytes: 7 * 1024,
      );
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('已完成 1/7 项'), findsOneWidget);
      expect(find.text('当前作品：重进前作品'), findsOneWidget);

      // dispose 旧页（模拟返回/关闭后的重进）。只 removeListener，不停任务。
      await tester.pumpWidget(_app(const SizedBox()));
      await tester.pump();
      expect(find.byType(PixivLibraryMergePage), findsNothing);
      expect(MigrationTaskController.instance.current?.kind,
          kPixivLibraryMergeTaskKind);
      // 旧页已 dispose：离开期间 report 不应触发已释放 State 的 setState。
      handle!.report(
        stage: 'items',
        completed: 2,
        total: 7,
        currentEntry: '离开期间作品',
        processedBytes: 2 * 1024,
        totalBytes: 7 * 1024,
      );
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.takeException(), isNull);
      expect(startCompleter.isCompleted, isFalse);

      // 重进：默认观察源仍是同一个 MigrationTaskController。
      await _pump(tester, PixivLibraryMergePage(dependencies: deps));
      expect(find.byType(PixivLibraryMergePage), findsOneWidget);
      expect(find.text('正在合并（后台运行）'), findsOneWidget);
      expect(find.text('已完成 2/7 项'), findsOneWidget);
      expect(find.text('当前作品：离开期间作品'), findsOneWidget);
      expectProgressBar(tester, 2 / 7);
      expect(startCompleter.isCompleted, isFalse);

      handle!.report(
        stage: 'items',
        completed: 3,
        total: 7,
        currentEntry: '重进后作品',
        processedBytes: 3 * 1024,
        totalBytes: 7 * 1024,
      );
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('已完成 3/7 项'), findsOneWidget);
      expect(find.text('当前作品：重进后作品'), findsOneWidget);
      expect(find.textContaining('已处理 3.0 KiB / 7.0 KiB'), findsOneWidget);
      expectProgressBar(tester, 3 / 7);

      handle!.report(
        stage: 'history',
        completed: 7,
        total: 7,
        currentEntry: '',
        processedBytes: 7 * 1024,
        totalBytes: 7 * 1024,
      );
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('已完成 7/7 项'), findsOneWidget);
      expect(find.text('阶段：继承本地阅读进度'), findsOneWidget);
      expect(MigrationTaskController.instance.progress!.completed, 7);
      expect(MigrationTaskController.instance.progress!.total, 7);
      expectProgressBar(tester, 1);
      expect(tester.takeException(), isNull);

      // 收尾：真实任务 finish；旧页 await 的 future 之后完成也不应再 setState。
      MigrationTaskController.instance.current?.finish(completed: true);
      startCompleter.complete(PixivLibraryMergeResult(
        mergeId: _kMergeId,
        success: true,
        report: _report(
          mergeId: _kMergeId,
          sourceRoot: '/virtual/源根',
          targetRoot: '/virtual/目标库',
          items: sevenSuccessItems(),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
