// 06 · C（旧入口接线）定向验收。
//
// 覆盖目标：**真实** AI 工具入口与 **真实** REST 入口在"持久完成"前后不得
// 提前报成功；失败必须暴露可恢复错误而不是 `ok:true` / `200`。
//
// 反例设计（为什么不能只测 fake adapter）：
// - 用 `AiCapabilities.registry.dispatch('manage_favorites', …)` 走真实工具，
//   而不是直接调 service —— 工具自己的 `await` 漏了就一定会红；
// - 用真 `PicaKeepAdminServer`（shelf + 真实 HttpClient）打 `/api/library/favorites`，
//   路由自己的 `await` 漏了也会红；
// - 用真实 SQLite 主库 + 真实组库（临时受管根），不是内存 fake；
// - 用 `LocalFavoriteGroupService.debugSetOperationGate` 在 journal 的
//   `prepared` 处真实停住：这是 test-only gate，不替换数据层，因此"未完成时
//   不能读到数据"是真实状态，不是断言桩。
//
// 失败注入用 gate 抛错（F2 约定 gate throw 会保留 journal 供恢复），这样
// REST/AI 必须把真实持久失败映射成可重试错误，而不是吞掉。

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/ai/ai_capabilities.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_context.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/server/server_app.dart';
import 'package:picakeep/server/server_config.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

/// 让真实 HTTP 客户端能连本地 shelf 服务（flutter_test 默认会挡网络）。
class _RealHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));

  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  late Directory workspace;
  late HttpOverrides? savedHttpOverrides;
  var serial = 0;

  setUpAll(() async {
    savedHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    workspace = await Directory.systemTemp.createTemp('pk06_external_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  void clearGate() => LocalFavoriteGroupService.debugSetOperationGate(null);

  /// 让本用例的 manager 与组服务都指向同一个新受管根。
  ///
  /// 顺序有意为之：先换 override，再由组服务 `debugReset()` 丢掉上一用例的上下文，
  /// 最后 `manager.init()` 会走 `prepareForManagerInitialization` 把两份上下文对齐。
  ///
  /// **还要清 pending 索引**：它固定在 `App.dataPath`，跨用例共享；不清的话
  /// 下一个用例会优先去打开上一个用例遗留的 sidecar（那里有故意失败留下的
  /// journal），把"隔离"变成新的失败来源。
  Future<String> freshContext() async {
    final root = await Directory('${workspace.path}/root-${serial++}').create();
    setManagedDataRootOverride(root.path);
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoritePendingContextIndex(App.dataPath).write(const []);
    await manager.init();
    await LocalFavoriteGroupService.instance.ensureReady();
    return root.path;
  }

  setUp(() async {
    clearGate();
    await freshContext();
    for (final folder in manager.folderNames) {
      await manager.deleteFolder(folder);
    }
  });

  tearDown(() async {
    clearGate();
    await coverOwnerBindingsSettledForTesting();
  });

  tearDownAll(() async {
    clearGate();
    await manager.dispose();
    await coverOwnerBindingsSettledForTesting();
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    HttpOverrides.global = savedHttpOverrides;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 sqlite 句柄可能仍占用；不把清理失败当业务失败。
    }
  });

  List<String> physicalFolderTables() {
    final root = LocalFavoriteGroupService.instance.context!.rootPaths.single;
    final db = sqlite3.open('$root/local_favorite.db', mode: OpenMode.readOnly);
    try {
      return db
          .select("SELECT name FROM sqlite_master WHERE type = 'table'")
          .map((row) => row['name'] as String)
          .toList();
    } finally {
      db.dispose();
    }
  }

  /// 在 journal 的**第一个**阶段停住；返回控制句柄。
  ({
    Future<bool> hit,
    void Function() release,
    List<String> phases,
    List<String> opIds
  }) stallGate() {
    final started = Completer<void>();
    final release = Completer<void>();
    final phases = <String>[];
    final opIds = <String>[];
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
      phases.add(phase.name);
      opIds.add(opId);
      if (!started.isCompleted) started.complete();
      await release.future;
    });
    final hit = started.future
        .then((_) => true)
        .timeout(const Duration(seconds: 15), onTimeout: () => false);
    return (
      hit: hit,
      release: () {
        if (!release.isCompleted) release.complete();
      },
      phases: phases,
      opIds: opIds,
    );
  }

  String? failedOpId;
  var failureGateHits = 0;

  void failGate() {
    failedOpId = null;
    failureGateHits = 0;
    LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
      if (phase == LocalFavoriteGroupJournalPhase.prepared &&
          failureGateHits == 0) {
        failedOpId = opId;
        failureGateHits++;
        throw StateError('fixture: persistent write failed');
      }
    });
  }

  Future<void> reopenCurrentContext() async {
    final root = LocalFavoriteGroupService.instance.context!.rootPaths.single;
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root],
      groupRootPath: root,
      contextIndexDirectory: App.dataPath,
    );
    await manager.init(dataRoots: [root]);
    await LocalFavoriteGroupService.instance.ensureReady();
  }

  Future<void> assertPreparedCreateRecovers(String folder) async {
    expect(failureGateHits, 1, reason: 'prepared gate必须真实命中一次');
    final opId = failedOpId;
    expect(opId, isNotNull);
    final actualOpId = opId!;
    expect(LocalFavoriteGroupService.instance.pendingOperationIds,
        contains(actualOpId));
    final preparedJournal = await LocalFavoriteGroupService
        .instance.storeOrNull!
        .findJournal(actualOpId);
    expect(preparedJournal?.phase, LocalFavoriteGroupJournalPhase.prepared);
    expect(preparedJournal?.input['folder'], folder);
    final pendingIndex =
        await LocalFavoritePendingContextIndex(App.dataPath).read();
    expect(pendingIndex.map((entry) => entry.opId), contains(actualOpId));
    expect(pendingIndex.single.sidecarPath,
        LocalFavoriteGroupService.instance.context!.sidecarPath);
    expect(physicalFolderTables(), isNot(contains(folder)));
    expect(manager.folderNames, isNot(contains(folder)));

    clearGate();
    await reopenCurrentContext();

    expect(LocalFavoriteGroupService.instance.pendingOperationIds, isEmpty);
    expect(LocalFavoriteGroupService.instance.pendingFolderNames, isEmpty);
    expect(manager.folderNames, contains(folder));
    expect(LocalFavoriteGroupService.instance.groupIdOfFolder(folder),
        localFavoriteDefaultGroupId);
    final journal = await LocalFavoriteGroupService.instance.storeOrNull!
        .findJournal(actualOpId);
    expect(journal?.phase, LocalFavoriteGroupJournalPhase.committed);
    final receipt = journal?.receiptJson;
    expect(receipt, isNotNull);

    // 第二次同根重启只读取已提交收据，不再次创建同名物理夹。
    await reopenCurrentContext();
    final replayed = await LocalFavoriteGroupService.instance.storeOrNull!
        .findJournal(actualOpId);
    expect(replayed?.phase, LocalFavoriteGroupJournalPhase.committed);
    expect(replayed?.receiptJson, receipt);
    expect(manager.folderNames.where((name) => name == folder), hasLength(1));
    expect(
        physicalFolderTables().where((name) => name == folder), hasLength(1));
    expect(
        await LocalFavoritePendingContextIndex(App.dataPath).read(), isEmpty);
  }

  /// 只在指定阶段停住：用来核对"物理已提交、metadata 未提交"这个真实窗口。
  ({Future<bool> hit, void Function() release, List<String> opIds})
      stallAtPhase(LocalFavoriteGroupJournalPhase target) {
    final started = Completer<void>();
    final release = Completer<void>();
    final opIds = <String>[];
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
      if (phase != target) return;
      opIds.add(opId);
      if (!started.isCompleted) started.complete();
      await release.future;
    });
    return (
      hit: started.future
          .then((_) => true)
          .timeout(const Duration(seconds: 15), onTimeout: () => false),
      release: () {
        if (!release.isCompleted) release.complete();
      },
      opIds: opIds,
    );
  }

  group('AI manage_favorites 真实入口', () {
    test('create_folder 在持久完成前不返回成功，完成后才可见', () async {
      final gate = stallGate();
      final pending = AiCapabilities.registry.dispatch(
        'manage_favorites',
        {'action': 'create_folder', 'folder': '门禁夹'},
      );
      var settled = false;
      unawaited(pending.then((_) => settled = true, onError: (_) {}));

      final hit = await gate.hit;
      expect(hit, isTrue,
          reason: 'gate 未触发：create_folder 没有走 journal（需与 F2 核对）');
      expect(gate.phases, ['prepared']);
      expect(gate.opIds, hasLength(1));
      expect(
          (await LocalFavoriteGroupService.instance.storeOrNull!
                  .findJournal(gate.opIds.single))
              ?.phase,
          LocalFavoriteGroupJournalPhase.prepared);
      expect(physicalFolderTables(), isNot(contains('门禁夹')));
      // 停住期间：工具尚未返回，夹也不该已可见（入队 != 成功）。
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(settled, isFalse, reason: '持久未完成时工具不得返回结果');
      expect(manager.folderNames, isNot(contains('门禁夹')),
          reason: 'prepare 阶段不应已对外可见');
      // 组快照也必须看不到 pending 新夹（§5.3.7：选择器/搜索/列表隐藏）。
      expect(LocalFavoriteGroupService.instance.hasFolder('门禁夹'), isFalse,
          reason: 'pending 新夹不得出现在组快照里');

      gate.release();
      final result = await pending;
      expect(result.ok, isTrue, reason: result.message);
      expect(manager.folderNames, contains('门禁夹'));
      expect(LocalFavoriteGroupService.instance.hasFolder('门禁夹'), isTrue);
    });

    test('物理已提交、metadata 未提交的窗口里列表与搜索仍看不到新夹', () async {
      // legacyApplied = 真实物理表已 commit、组库 metadata 尚未提交。
      final gate = stallAtPhase(LocalFavoriteGroupJournalPhase.legacyApplied);
      final pending = AiCapabilities.registry.dispatch(
        'manage_favorites',
        {'action': 'create_folder', 'folder': '窗口中夹'},
      );

      final hit = await gate.hit;
      expect(hit, isTrue, reason: 'gate 未在 legacyApplied 停住');
      expect(gate.opIds, hasLength(1));
      expect(
          (await LocalFavoriteGroupService.instance.storeOrNull!
                  .findJournal(gate.opIds.single))
              ?.phase,
          LocalFavoriteGroupJournalPhase.legacyApplied);
      expect(physicalFolderTables(), contains('窗口中夹'));
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // 物理表已经存在（这是真实状态），但对外仍必须不可见。
      expect(manager.folderNames, isNot(contains('窗口中夹')),
          reason: 'metadata 未提交时不得出现在夹列表');
      expect(manager.search('窗口中夹'), isEmpty, reason: 'metadata 未提交时不得出现在全库搜索');
      expect(LocalFavoriteGroupService.instance.hasFolder('窗口中夹'), isFalse);
      // 工具读动作同样不能提前看到它。
      final listFolders = await AiCapabilities.registry
          .dispatch('manage_favorites', {'action': 'list_folders'});
      expect(listFolders.ok, isTrue);
      expect((listFolders.data as Map)['folders'], isNot(contains('窗口中夹')));

      gate.release();
      final result = await pending;
      expect(result.ok, isTrue, reason: result.message);
      expect(manager.folderNames, contains('窗口中夹'));
      expect(LocalFavoriteGroupService.instance.hasFolder('窗口中夹'), isTrue);
    });

    test('失败保留journal，重新就绪后按同一op恢复预定夹和默认归属', () async {
      failGate();
      final failed = await AiCapabilities.registry.dispatch(
        'manage_favorites',
        {'action': 'create_folder', 'folder': '恢复夹'},
      );
      expect(failed.ok, isFalse);
      expect(failedOpId, isNotNull);
      expect(manager.folderNames, isNot(contains('恢复夹')));

      // 真实恢复路径：重新打开同一根重放prepare输入，建立原定夹与收据。
      await assertPreparedCreateRecovers('恢复夹');
    });

    test('create_folder 持久失败时返回 failure，不伪造成功', () async {
      failGate();
      final result = await AiCapabilities.registry.dispatch(
        'manage_favorites',
        {'action': 'create_folder', 'folder': '失败夹'},
      );
      expect(result.ok, isFalse);
      expect(result.message, isNotNull);
      expect(result.message, contains('创建收藏夹失败'));
      expect(failureGateHits, 1, reason: 'AI create失败必须命中prepared gate');
      expect(failedOpId, isNotNull);
      expect(manager.folderNames, isNot(contains('失败夹')));
    });

    test('add_comic 到不存在的夹：failure 且不落库', () async {
      final result = await AiCapabilities.registry.dispatch(
        'manage_favorites',
        {
          'action': 'add_comic',
          'folder': '压根不存在的夹',
          'comic_id': '123',
          'source': 'jm',
          'title': 'Fixture',
        },
      );
      expect(result.ok, isFalse);
      expect(result.message, isNotNull);
      // 失败也必须暴露原因，而不是静默 200。
      expect(result.message, isNotEmpty);
    });

    test('remove_comic 不存在的夹：failure 而非成功', () async {
      final result = await AiCapabilities.registry.dispatch(
        'manage_favorites',
        {
          'action': 'remove_comic',
          'folder': '压根不存在的夹',
          'comic_id': '123',
          'source': 'jm',
        },
      );
      expect(result.ok, isFalse);
    });
  });

  group('REST /api/library/favorites 真实入口', () {
    PicaKeepAdminServer? server;
    HttpClient? client;
    late String base;

    Future<void> startServer(String root) async {
      client = HttpClient();
      final nextServer = PicaKeepAdminServer(
        configPath: '${workspace.path}/server-${serial++}.data',
      );
      server = nextServer;
      await nextServer.start(
        config: PicaKeepServerConfig.defaults().copyWith(
          host: '127.0.0.1',
          port: 0,
          managedDataRoot: root,
          consolePassword: 'test-password',
        ),
      );
      final statusUrl = nextServer.buildStatusPayload()['statusUrl'] as String;
      base = statusUrl.substring(0, statusUrl.length - '/status'.length);
      // start() 会按 config 重新应用受管根并重开两库：让 service 也跟上。
      await LocalFavoriteGroupService.instance.ensureReady();
    }

    Future<({int status, Map<String, dynamic> body})> send(
      String method,
      String path, {
      Map<String, dynamic>? body,
    }) async {
      final request = await client!.openUrl(method, Uri.parse('$base$path'));
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response = await request.close();
      final text = await response.transform(utf8.decoder).join();
      final decoded = text.trim().isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>;
      return (status: response.statusCode, body: decoded);
    }

    tearDown(() async {
      clearGate();
      client?.close(force: true);
      client = null;
      final running = server;
      server = null;
      await running?.stop();
    });

    test('POST 新建夹在持久完成前不返回 200，完成后才可见', () async {
      await startServer(await freshContext());
      final gate = stallGate();

      var responded = false;
      final pending =
          send('POST', '/api/library/favorites', body: {'name': '网门禁夹'})
              .then((value) {
        responded = true;
        return value;
      });

      final hit = await gate.hit;
      expect(hit, isTrue, reason: 'gate 未触发：REST 新建夹没有走 journal');
      expect(gate.phases, ['prepared']);
      expect(gate.opIds, hasLength(1));
      expect(
          (await LocalFavoriteGroupService.instance.storeOrNull!
                  .findJournal(gate.opIds.single))
              ?.phase,
          LocalFavoriteGroupJournalPhase.prepared);
      expect(physicalFolderTables(), isNot(contains('网门禁夹')));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(responded, isFalse, reason: '持久未完成时 REST 不得返回响应');

      gate.release();
      final response = await pending;
      expect(response.status, 200);
      expect(response.body['ok'], isTrue);
      expect(manager.folderNames, contains('网门禁夹'));
    });

    test('POST 持久失败映射为可恢复错误，而不是 ok', () async {
      await startServer(await freshContext());
      failGate();

      final response =
          await send('POST', '/api/library/favorites', body: {'name': '网失败夹'});
      expect(response.status, isNot(200));
      expect(response.body['ok'], isNull);
      expect(response.body['code'], isNotNull,
          reason: '失败响应必须带稳定错误码，客户端才能区分重试');
      expect(response.body['retryable'], isNotNull);
      expect(failureGateHits, 1, reason: 'REST create失败必须命中prepared gate');
      expect(failedOpId, isNotNull);
      expect(manager.folderNames, isNot(contains('网失败夹')));

      // 端点未报成功；后续重启必须按已经prepare的真实输入完成，而非丢弃操作。
      await assertPreparedCreateRecovers('网失败夹');
    });

    test('PUT/DELETE 走同一完成边界：不存在夹不返回 200', () async {
      await startServer(await freshContext());

      final rename = await send(
          'PUT', '/api/library/favorites/${Uri.encodeComponent('无此夹')}',
          body: {'newName': '改名目标'});
      expect(rename.status, isNot(200), reason: '重命名不存在的夹不能报成功');

      final remove = await send(
          'DELETE', '/api/library/favorites/${Uri.encodeComponent('无此夹')}');
      expect(remove.status, isNot(200));
    });
  });
}
