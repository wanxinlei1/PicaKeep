// 收藏「更新信息」unchanged / notFound 三态回归（89 §15 T8）。
//
// 真机反馈（2026-12-22）：点「更新信息」toast「已更新 0 条，2 条更新失败。
// 原因示例：本地记录未找到」——匹配写回已经写过 name/author/tags/cover，再点
// 更新拿到相同详情 → updateComicInfo 返回 false（无变化）被一律当失败。
//
// 这里用真实本地收藏库 + 假 jm 源 + 注入统一详情 fetcher（不联网）验证：
// - 库里已与详情完全一致 → unchanged 计数、failed=0、摘要「已是最新」；
// - 记录真的不存在 → 仍计 failed 且文案才是「本地记录未找到」；
// - 库改一处后再更新 → updated=1、unchanged 保留其余。
library;

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_auto_update.dart';
import 'package:picakeep/foundation/local_favorites_update.dart';
import 'package:picakeep/foundation/online_detail_tags.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationCachePath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

const String _dtoTitle = '新标题';
const String _dtoAuthor = '新作者';
const String _dtoCover = 'https://x.invalid/new-cover.jpg';
const List<String> _dtoTags = ['新标签1', '新标签2'];

FavoriteItem _item(
  String target, {
  String name = _dtoTitle,
  String author = _dtoAuthor,
  List<String> tags = _dtoTags,
  String coverPath = _dtoCover,
}) =>
    FavoriteItem(
      target: target,
      name: name,
      coverPath: coverPath,
      author: author,
      type: FavoriteType.jm,
      tags: List<String>.from(tags),
    );

/// 与 [_item] 默认值完全一致的详情（模拟「匹配写回后已是最新」）。
OnlineDetailInfo _dto(String target) => OnlineDetailInfo(
      sourceKey: 'jm',
      target: target,
      title: _dtoTitle,
      author: _dtoAuthor,
      coverPath: _dtoCover,
      tags: _dtoTags,
      fetchedAt: DateTime(2026, 12, 22),
    );

/// 注册一个带 `loadComicInfo` 的假 jm 源：生产路径只拿它判「该源是否支持
/// 更新信息」（loader 非空），详情取数走注入的 `onlineDetailInfoFetcher`。
ComicSource _installFakeJm() {
  final source = ComicSource.named(
    key: 'jm',
    name: 'JM 更新测试源',
    requiresLogin: false,
    favoriteData: FavoriteData(
      key: 'jm',
      title: 'JM 收藏',
      loadComic: (page, [folder]) async => const Res<List<BaseComic>>([]),
      loadComicInfo: (target) async =>
          const Res<FavoriteInfoPatch>(FavoriteInfoPatch()),
    ),
  );
  ComicSource.sources.add(source);
  return source;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(clearOnlineDetailInfoCache);
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
    );
  }

  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  late Directory workspace;
  late Directory root;
  var serial = 0;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk_t8_update_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  setUp(() async {
    // 124 §124.21：更新信息成功会写自动更新记录（prefs）；每个用例从空表开始。
    SharedPreferences.setMockInitialValues(<String, Object>{});
    root = await Directory('${workspace.path}/${serial++}').create();
    setManagedDataRootOverride(root.path);
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: [root.path]);
    await manager.createFolder('A');
  });

  tearDown(() async {
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    await workspace.delete(recursive: true);
  });

  group('89 §15 T8：无变化（已是最新）不再算失败', () {
    test('真机场景：2 条库内已与详情一致 → updated=0 / unchanged=2 / failed=0', () async {
      final source = _installFakeJm();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic('A', _item('1466163'));
      await manager.addComic('A', _item('1466164'));
      final stored = manager.getAllComics('A');

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: stored,
        onlineDetailInfoFetcher: (sourceKey, target) async => _dto(target),
      );

      expect(report.total, 2);
      expect(report.updated, 0);
      expect(report.unchanged, 2);
      expect(report.failed, 0);
      expect(report.unsupported, 0);
      expect(report.firstErrorMessage, isNull);
      final summary = buildLocalFavoriteUpdateSummary(report);
      expect(summary, contains('2 条已是最新'));
      expect(summary, isNot(contains('更新失败')));
      expect(summary, isNot(contains('本地记录未找到')));

      // 不因「无变化」改动库内任何值 / 不动收藏时间。
      final after = manager.getAllComics('A');
      expect(after.map((c) => c.name), everyElement(_dtoTitle));
    });

    test('一条改动、一条已一致 → updated=1 / unchanged=1 / failed=0', () async {
      final source = _installFakeJm();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic('A', _item('1466163'));
      await manager.addComic('A', _item('1466164', name: '被手动改过的旧标题'));
      final stored = manager.getAllComics('A');

      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: stored,
        onlineDetailInfoFetcher: (sourceKey, target) async => _dto(target),
      );

      expect(report.total, 2);
      expect(report.updated, 1);
      expect(report.unchanged, 1);
      expect(report.failed, 0);
      expect(report.firstErrorMessage, isNull);
      final summary = buildLocalFavoriteUpdateSummary(report);
      expect(summary, contains('已更新 1 条'));
      expect(summary, contains('1 条已是最新'));
      expect(summary, isNot(contains('失败')));
      // 改动的那条确认写回，未变化的保持原样。
      final after = manager.getAllComics('A');
      expect(
        after.firstWhere((c) => c.target == '1466164').name,
        _dtoTitle,
      );
      expect(
        after.firstWhere((c) => c.target == '1466163').name,
        _dtoTitle,
      );
    });

    test('记录真的不存在 → failed=1，文案才是「本地记录未找到」', () async {
      final source = _installFakeJm();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic('A', _item('1466163'));

      // target 不在库里（合法 jm 数字 id，详情能取到）：写回时按 (target, type)
      // 找不到 → notFound（区别于「无变化」）。
      final ghost = _item('999999');
      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [ghost],
        onlineDetailInfoFetcher: (sourceKey, target) async => _dto(target),
      );

      expect(report.total, 1);
      expect(report.updated, 0);
      expect(report.unchanged, 0);
      expect(report.failed, 1);
      expect(report.firstErrorMessage, '本地记录未找到');
      final summary = buildLocalFavoriteUpdateSummary(report);
      expect(summary, contains('1 条更新失败'));
      expect(summary, contains('本地记录未找到'));
      // 不得新建记录（更新不得变成新增）。
      expect(manager.getAllComics('A').map((c) => c.target), ['1466163']);
    });
  });

  group('三态结果与报告口径', () {
    test('LocalFavoriteComicInfoUpdateOutcome 三态都可由 manager 路径得到', () async {
      await manager.addComic('A', _item('1466163'));

      final unchanged = await manager.updateComicInfoOutcome(
        'A',
        '1466163',
        FavoriteType.jm.key,
        name: _dtoTitle,
        author: _dtoAuthor,
        tags: _dtoTags,
        coverPath: _dtoCover,
      );
      expect(unchanged, LocalFavoriteComicInfoUpdateOutcome.unchanged);

      final updated = await manager.updateComicInfoOutcome(
        'A',
        '1466163',
        FavoriteType.jm.key,
        name: '另一个标题',
      );
      expect(updated, LocalFavoriteComicInfoUpdateOutcome.updated);

      final notFound = await manager.updateComicInfoOutcome(
        'A',
        'ghost',
        FavoriteType.jm.key,
        name: 'x',
      );
      expect(notFound, LocalFavoriteComicInfoUpdateOutcome.notFound);
    });

    test('旧 bool API 语义不变：updated=true，unchanged/notFound=false', () async {
      await manager.addComic('A', _item('1466163'));

      final unchanged = await manager.updateComicInfo(
        'A',
        '1466163',
        FavoriteType.jm.key,
        name: _dtoTitle,
      );
      expect(unchanged, isFalse, reason: 'false 仍表示「没有实际变化」');

      final updated = await manager.updateComicInfo(
        'A',
        '1466163',
        FavoriteType.jm.key,
        name: '另一个标题',
      );
      expect(updated, isTrue);

      final notFound = await manager.updateComicInfo(
        'A',
        'ghost',
        FavoriteType.jm.key,
        name: 'x',
      );
      expect(notFound, isFalse);
    });

    test('摘要：全 failed 仍保留旧口径「已更新 0 条，N 条更新失败」', () {
      const report = LocalFavoriteUpdateReport(
        total: 2,
        updated: 0,
        unsupported: 0,
        failed: 2,
        cancelled: false,
        firstErrorMessage: '本地记录未找到',
      );
      final summary = buildLocalFavoriteUpdateSummary(report);
      expect(summary, contains('已更新 0 条'));
      expect(summary, contains('2 条更新失败'));
      expect(summary, contains('本地记录未找到'));
    });

    test('摘要：更新与已是最新同时出现时两者都报，不报失败', () {
      const report = LocalFavoriteUpdateReport(
        total: 3,
        updated: 1,
        unchanged: 2,
        unsupported: 0,
        failed: 0,
        cancelled: false,
      );
      final summary = buildLocalFavoriteUpdateSummary(report);
      expect(summary, '已更新 1 条，2 条已是最新');
    });
  });

  // ── 124 §124.21：更新信息成功 → 同时写自动更新「成功记录」 ────────────────
  group('124 §124.21：更新信息成功写自动更新记录', () {
    test('updated / unchanged 都写成功记录（key 同自动队列；其它记录保留）', () async {
      final source = _installFakeJm();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic('A', _item('1466163')); // 与详情一致 → unchanged
      await manager.addComic('A', _item('1466164', name: '旧标题')); // → updated
      final stored = manager.getAllComics('A');

      // 预置一条别的记录：更新信息只改自己的 key，其它条目必须原样保留。
      final otherKey = localFavoriteAutoUpdateRecordKey('B', _item('1'));
      final older = DateTime(2026, 12, 25, 9);
      await saveLocalFavoriteAutoUpdateRecords(
          <String, LocalFavoriteAutoUpdateRecord>{
        otherKey: LocalFavoriteAutoUpdateRecord(
          lastAttemptAt: older,
          succeeded: false,
        ),
      });

      final before = DateTime.now();
      final report = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: stored,
        onlineDetailInfoFetcher: (sourceKey, target) async => _dto(target),
      );
      final after = DateTime.now();
      expect(report.total, 2);
      expect(report.updated, 1);
      expect(report.unchanged, 1);
      expect(report.failed, 0);
      expect(report.unsupported, 0);

      final records = await loadLocalFavoriteAutoUpdateRecords();
      for (final comic in stored) {
        final key = localFavoriteAutoUpdateRecordKey('A', comic);
        final record = records[key];
        expect(record, isNotNull, reason: '成功条目应写自动更新记录：$key');
        expect(record!.succeeded, isTrue);
        expect(record.lastAttemptAt.isBefore(before), isFalse);
        expect(record.lastAttemptAt.isAfter(after), isFalse);
        // 与自动队列同一判据：有成功记录 → 不再需要（不会再被重新入队）。
        expect(
          localFavoriteNeedsAutoUpdate(comic, record: record, now: after),
          isFalse,
        );
      }
      expect(records[otherKey]!.succeeded, isFalse, reason: '其它记录不得被覆盖');
      expect(records[otherKey]!.lastAttemptAt, older);
    });

    test('notFound / 详情失败不写成功记录', () async {
      final source = _installFakeJm();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic('A', _item('1466163'));

      // notFound：写回时库里找不到该条，不算成功。
      final ghost = _item('999999');
      final ghostReport = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: [ghost],
        onlineDetailInfoFetcher: (sourceKey, target) async => _dto(target),
      );
      expect(ghostReport.failed, 1);
      expect(
        (await loadLocalFavoriteAutoUpdateRecords())[
            localFavoriteAutoUpdateRecordKey('A', ghost)],
        isNull,
        reason: 'notFound 不算成功，不得写成功记录',
      );

      // 详情失败（fetcher 返回 null）→ failed，不写成功记录。
      final stored = manager.getAllComics('A');
      final failedReport = await updateLocalFavoritesCardInfo(
        'A',
        explicitComics: stored,
        onlineDetailInfoFetcher: (sourceKey, target) async => null,
      );
      expect(failedReport.failed, 1);
      final records = await loadLocalFavoriteAutoUpdateRecords();
      expect(
        records[localFavoriteAutoUpdateRecordKey('A', stored.single)],
        isNull,
      );
    });
  });
}
