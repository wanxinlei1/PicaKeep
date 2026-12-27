// 「收藏更新信息成功 → 匹配队列同步已匹配」定向测试（124 §124.16 / §124.18）。
//
// 覆盖三层：
// 1. VeneraMatchStore.markMatchedByFavoriteIdentity(Detailed)：按收藏身份找待匹配行
//    → matched；逐级放宽命中（三样全等 → 忽略 folder 的 target+type → 仅 target）、
//    命中即止、多行全标 / 幂等 / 已 matched 与 ignored 不动 / 根隔离 / 未命中诊断；
// 2. VeneraFavoriteUpdateMatchSync：空根跳过、异常吞掉返回 0、正常标记、详细结果
//    （命中层级 / 未命中诊断 / 幂等 0）；
// 3. 真实 updateLocalFavoritesCardInfo（内置 jm 源 + 假 onlineDetailInfoFetcher）：
//    更新成功 → entry matched（meta / via / favoriteWriteState 齐全）；
//    unchanged（已是最新）也同步；已 matched 行不被覆盖；无暂存根不报错；
//    defaultLocalFavoriteAutoUpdateRunner 同样触发（自动更新链路）；
//    folder / type 口径对不上时放宽命中（124.18 真机场景）；
//    日志：兼容命中 info、真未命中 warning（含 folder/target/type）、幂等 / 空根不误报。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_auto_update.dart';
import 'package:picakeep/foundation/local_favorites_update.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/venera_import_marker.dart'
    show kVeneraStagingRootPrefsKey;
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_sync.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

const String _rootA = r'D:\venera_root_a';
const String _rootB = r'D:\venera_root_b';
const String _folder = 'PicaKeep-已下载';
const String _target = '1466163';
const int _type = 2; // FavoriteType.jm

String _meta({
  String title = '新标题',
  String author = '新作者',
  String cover = 'https://x.invalid/new-cover.jpg',
  List<String> tags = const <String>['新标签A'],
  String sourceName = 'jm',
}) =>
    VeneraMatchMeta(
      title: title,
      author: author,
      cover: cover,
      tags: tags,
      sourceName: sourceName,
    ).encode();

Future<void> _seed(
  VeneraMatchStore store, {
  required String entryId,
  required bool covered,
  String root = _rootA,
  String? favoriteFolder = _folder,
  String? favoriteTarget = _target,
  int? favoriteType = _type,
  String? sourceKey = 'jm',
  String? comicId = _target,
}) {
  return store.insertBaselineEntry(
    rootPath: root,
    entryId: entryId,
    directoryName: entryId,
    covered: covered,
    sourceKey: sourceKey,
    comicId: comicId,
    title: '标题-$entryId',
    favoriteFolder: favoriteFolder,
    favoriteTarget: favoriteTarget,
    favoriteType: favoriteType,
  );
}

/// 走 Detailed 版（124.18）：默认用「三样全等」的收藏身份，可覆盖 folder / target / type。
Future<VeneraFavoriteIdentityMatchResult> _detailed(
  VeneraMatchStore store, {
  String root = _rootA,
  String folder = _folder,
  String target = _target,
  int type = _type,
  String metaTitle = '新标题',
}) {
  return store.markMatchedByFavoriteIdentityDetailed(
    rootPath: root,
    favoriteFolder: folder,
    favoriteTarget: target,
    favoriteType: type,
    matchedSourceKey: 'jm',
    matchedTarget: target,
    matchedComicId: target,
    matchVia: VeneraMatchVia.favoriteUpdate,
    matchedMetaJson: _meta(title: metaTitle),
    favoriteWriteState: VeneraFavoriteWriteState.updated,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows) {
    sqlite_open.open.overrideFor(
      sqlite_open.OperatingSystem.windows,
      () => DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
  }

  late Directory workspace;
  var serial = 0;

  VeneraMatchStore newStore() => VeneraMatchStore(
        dbPath: p.join(workspace.path, 'store-${serial++}.db'),
      );

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_fav_update_match_');
    serial = 0;
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 sqlite 句柄偶尔延迟释放；残留交给系统临时目录。
    }
  });

  group('VeneraMatchStore.markMatchedByFavoriteIdentity', () {
    test('同一收藏的 covered + uncovered 两行都标 matched，字段齐全、错误清空',
        () async {
      final store = newStore();
      await _seed(store, entryId: 'e-covered', covered: true);
      await _seed(store, entryId: 'e-uncovered', covered: false);
      // 先给一行记一条失败，验证同步成功后清掉 last_error_*。
      await store.recordFailure(
        rootPath: _rootA,
        entryId: 'e-uncovered',
        outcome: VeneraMatchOutcome.failed,
        message: '旧失败',
      );

      final meta = _meta();
      final marked = await store.markMatchedByFavoriteIdentity(
        rootPath: _rootA,
        favoriteFolder: _folder,
        favoriteTarget: _target,
        favoriteType: _type,
        matchedSourceKey: 'jm',
        matchedTarget: _target,
        matchedComicId: _target,
        matchVia: VeneraMatchVia.favoriteUpdate,
        matchedMetaJson: meta,
        favoriteWriteState: VeneraFavoriteWriteState.updated,
      );
      expect(marked, 2);

      for (final id in <String>['e-covered', 'e-uncovered']) {
        final entry = await store.entry(rootPath: _rootA, entryId: id);
        expect(entry, isNotNull);
        expect(entry!.state, VeneraMatchState.matched, reason: id);
        expect(entry.matchVia, VeneraMatchVia.favoriteUpdate);
        expect(entry.matchedSourceKey, 'jm');
        expect(entry.matchedTarget, _target);
        expect(entry.matchedComicId, _target);
        expect(entry.similarity, isNull);
        expect(entry.favoriteWriteState, VeneraFavoriteWriteState.updated);
        expect(entry.matchedAt, isNotNull);
        expect(entry.lastErrorKind, isNull);
        expect(entry.lastErrorMessage, isNull);
        expect(
          entry.attemptCount,
          id == 'e-uncovered' ? 1 : 0,
          reason: '同步不是匹配尝试：保持原计数（e-uncovered 有 1 次失败记录），不再 +1',
        );
        final parsed = entry.matchedMeta;
        expect(parsed, isNotNull);
        expect(parsed!.title, '新标题');
        expect(parsed.author, '新作者');
        expect(parsed.cover, 'https://x.invalid/new-cover.jpg');
        expect(parsed.tags, <String>['新标签A']);
        expect(parsed.sourceName, 'jm');
      }
      expect(await store.counts(rootPath: _rootA), <VeneraMatchState, int>{
        VeneraMatchState.covered: 0,
        VeneraMatchState.uncovered: 0,
        VeneraMatchState.matched: 2,
        VeneraMatchState.ignored: 0,
      });
    });

    test('幂等：第二次调用返回 0，不覆盖第一次写入的 matched 字段', () async {
      final store = newStore();
      await _seed(store, entryId: 'e1', covered: true);
      final first = await store.markMatchedByFavoriteIdentity(
        rootPath: _rootA,
        favoriteFolder: _folder,
        favoriteTarget: _target,
        favoriteType: _type,
        matchedSourceKey: 'jm',
        matchedTarget: _target,
        matchedComicId: _target,
        matchVia: VeneraMatchVia.favoriteUpdate,
        matchedMetaJson: _meta(title: '首次标题'),
        favoriteWriteState: VeneraFavoriteWriteState.updated,
      );
      expect(first, 1);
      final before = await store.entry(rootPath: _rootA, entryId: 'e1');

      final second = await store.markMatchedByFavoriteIdentity(
        rootPath: _rootA,
        favoriteFolder: _folder,
        favoriteTarget: _target,
        favoriteType: _type,
        matchedSourceKey: 'other',
        matchedTarget: 'other-target',
        matchedComicId: 'other-id',
        matchVia: VeneraMatchVia.auto,
        matchedMetaJson: _meta(title: '第二次标题'),
        favoriteWriteState: VeneraFavoriteWriteState.failed,
      );
      expect(second, 0);
      final after = await store.entry(rootPath: _rootA, entryId: 'e1');
      expect(after!.state, before!.state);
      expect(after.matchVia, VeneraMatchVia.favoriteUpdate);
      expect(after.matchedSourceKey, 'jm');
      expect(after.matchedTarget, _target);
      expect(after.matchedMetaJson, before.matchedMetaJson);
      expect(after.favoriteWriteState, VeneraFavoriteWriteState.updated);
      expect(after.updatedAt, before.updatedAt);
    });

    test('已手动 matched 的行不被更新信息同步覆盖；ignored 行保持 ignored', () async {
      final store = newStore();
      await _seed(store, entryId: 'e-manual', covered: true);
      await _seed(store, entryId: 'e-ignored', covered: false);
      await store.markMatched(
        rootPath: _rootA,
        entryId: 'e-manual',
        matchedSourceKey: 'jm',
        matchedTarget: 'manual-target',
        matchedComicId: 'manual-id',
        matchVia: VeneraMatchVia.manual,
        matchedMetaJson: _meta(title: '手动标题'),
      );
      await store.markIgnored(rootPath: _rootA, entryId: 'e-ignored');

      final marked = await store.markMatchedByFavoriteIdentity(
        rootPath: _rootA,
        favoriteFolder: _folder,
        favoriteTarget: _target,
        favoriteType: _type,
        matchedSourceKey: 'jm',
        matchedTarget: _target,
        matchedComicId: _target,
        matchVia: VeneraMatchVia.favoriteUpdate,
        matchedMetaJson: _meta(title: '同步标题'),
        favoriteWriteState: VeneraFavoriteWriteState.updated,
      );
      expect(marked, 0);
      final manual = await store.entry(rootPath: _rootA, entryId: 'e-manual');
      expect(manual!.matchVia, VeneraMatchVia.manual);
      expect(manual.matchedTarget, 'manual-target');
      expect(manual.matchedMeta!.title, '手动标题');
      final ignored = await store.entry(rootPath: _rootA, entryId: 'e-ignored');
      expect(ignored!.state, VeneraMatchState.ignored);
      expect(ignored.matchVia, isNull);
    });

    test('精确命中优先（命中即止）：三样全等命中时不顺带标记夹名 / type 不同的同 target 行；target 不同 / 无线索不命中',
        () async {
      // 124.18 放宽后仍保持：a 层（三样全等）命中即止，b/c 层的同 target 行不动。
      // 原来是「任一不同都不命中」，现在改为「有精确命中时不顺带标更宽层的行」；
      // 「没有精确命中时逐级放宽」由下面独立用例覆盖。
      final store = newStore();
      await _seed(store, entryId: 'e-folder', covered: true, favoriteFolder: '别的夹');
      await _seed(store, entryId: 'e-target', covered: true, favoriteTarget: '999');
      await _seed(store, entryId: 'e-type', covered: true, favoriteType: 0);
      await _seed(store, entryId: 'e-no-clue', covered: true,
          favoriteFolder: null, favoriteTarget: null, favoriteType: null);
      await _seed(store, entryId: 'e-hit', covered: true);

      final marked = await store.markMatchedByFavoriteIdentity(
        rootPath: _rootA,
        favoriteFolder: _folder,
        favoriteTarget: _target,
        favoriteType: _type,
        matchedSourceKey: 'jm',
        matchedTarget: _target,
        matchedComicId: _target,
        matchVia: VeneraMatchVia.favoriteUpdate,
        matchedMetaJson: _meta(),
      );
      expect(marked, 1);
      final counts = await store.counts(rootPath: _rootA);
      expect(counts[VeneraMatchState.matched], 1);
      expect(counts[VeneraMatchState.covered], 4);
      final hit = await store.entry(rootPath: _rootA, entryId: 'e-hit');
      expect(hit!.state, VeneraMatchState.matched);
    });

    test('根隔离：另一暂存根下同身份的待匹配行不动', () async {
      final store = newStore();
      await _seed(store, entryId: 'e-a', covered: true, root: _rootA);
      await _seed(store, entryId: 'e-b', covered: true, root: _rootB);

      final marked = await store.markMatchedByFavoriteIdentity(
        rootPath: _rootA,
        favoriteFolder: _folder,
        favoriteTarget: _target,
        favoriteType: _type,
        matchedSourceKey: 'jm',
        matchedTarget: _target,
        matchedComicId: _target,
        matchVia: VeneraMatchVia.favoriteUpdate,
        matchedMetaJson: _meta(),
      );
      expect(marked, 1);
      expect(
        (await store.entry(rootPath: _rootA, entryId: 'e-a'))!.state,
        VeneraMatchState.matched,
      );
      expect(
        (await store.entry(rootPath: _rootB, entryId: 'e-b'))!.state,
        VeneraMatchState.covered,
      );
    });

    test('找不到待匹配行：静默返回 0，不建行、不改计数', () async {
      final store = newStore();
      await _seed(store, entryId: 'e1', covered: true, favoriteFolder: null,
          favoriteTarget: null, favoriteType: null);
      final marked = await store.markMatchedByFavoriteIdentity(
        rootPath: _rootA,
        favoriteFolder: _folder,
        favoriteTarget: _target,
        favoriteType: _type,
        matchedSourceKey: 'jm',
        matchedTarget: _target,
        matchedComicId: _target,
        matchVia: VeneraMatchVia.favoriteUpdate,
        matchedMetaJson: _meta(),
      );
      expect(marked, 0);
      expect(await store.listEntries(rootPath: _rootA), hasLength(1));
      expect((await store.counts(rootPath: _rootA))[VeneraMatchState.matched], 0);
    });

    test('空根 / 空夹名 / 空 target：返回 0 且不建库文件', () async {
      final dbPath = p.join(workspace.path, 'empty-store.db');
      final store = VeneraMatchStore(dbPath: dbPath);
      for (final args in <(String, String, String)>[
        ('', _folder, _target),
        (_rootA, '  ', _target),
        (_rootA, _folder, '  '),
      ]) {
        final marked = await store.markMatchedByFavoriteIdentity(
          rootPath: args.$1,
          favoriteFolder: args.$2,
          favoriteTarget: args.$3,
          favoriteType: _type,
          matchedSourceKey: 'jm',
          matchedTarget: _target,
          matchedComicId: _target,
          matchVia: VeneraMatchVia.favoriteUpdate,
          matchedMetaJson: _meta(),
        );
        expect(marked, 0);
      }
      expect(File(dbPath).existsSync(), isFalse);
    });

    test('match_via 新值可落库并按 name 反查；旧值仍可解析', () async {
      expect(VeneraMatchVia.tryParse('favoriteUpdate'), VeneraMatchVia.favoriteUpdate);
      expect(VeneraMatchVia.tryParse('covered'), VeneraMatchVia.covered);
      expect(VeneraMatchVia.tryParse('auto'), VeneraMatchVia.auto);
      expect(VeneraMatchVia.tryParse('manual'), VeneraMatchVia.manual);
      expect(VeneraMatchVia.tryParse('unknown'), isNull);
    });

    // ── 124.18 逐级放宽查找 ──────────────────────────────────────────────

    test('放宽 b：folder 不同但 target + type 相同 → 忽略 folder 命中（tier=targetAndType）；同 target 其它 type 不动',
        () async {
      final store = newStore();
      await _seed(store, entryId: 'e-other-folder', covered: true,
          favoriteFolder: '别的夹', favoriteTarget: _target, favoriteType: _type);
      await _seed(store, entryId: 'e-other-type', covered: true,
          favoriteFolder: '别的夹', favoriteTarget: _target, favoriteType: 0);

      // 传入的夹名在库里没有任何行 → 跳过 a 层，走 b 层（target + type）。
      final result = await _detailed(store, folder: _folder);
      expect(result.marked, 1);
      expect(result.tier, VeneraFavoriteIdentityMatchTier.targetAndType);
      expect(result.usedFallback, isTrue);
      expect(result.matched, isTrue);
      expect(result.miss, isNull);
      expect(result.isMiss, isFalse);

      final hit = await store.entry(rootPath: _rootA, entryId: 'e-other-folder');
      expect(hit!.state, VeneraMatchState.matched);
      expect(hit.matchVia, VeneraMatchVia.favoriteUpdate);
      expect(hit.matchedMeta!.title, '新标题');
      final otherType = await store.entry(rootPath: _rootA, entryId: 'e-other-type');
      expect(otherType!.state, VeneraMatchState.covered,
          reason: 'b 层只看 target + type，type 不同的行不能顺带标');
    });

    test('放宽 c：folder 与 target 相同但 type 不同 → 仅按 target 命中（tier=targetOnly）',
        () async {
      final store = newStore();
      await _seed(store, entryId: 'e1', covered: true,
          favoriteFolder: _folder, favoriteTarget: _target, favoriteType: 0);

      final result = await _detailed(store, type: _type);
      expect(result.marked, 1);
      expect(result.tier, VeneraFavoriteIdentityMatchTier.targetOnly);
      expect(result.usedFallback, isTrue);
      final entry = await store.entry(rootPath: _rootA, entryId: 'e1');
      expect(entry!.state, VeneraMatchState.matched);
      expect(entry.favoriteFolder, _folder, reason: '标记不改写原收藏线索');
      expect(entry.favoriteType, 0, reason: '标记不改写原收藏线索');
      expect(entry.attemptCount, 0);
    });

    test('放宽 c 歧义多行：仅 target 相同且 folder / type 各异（covered + uncovered）→ 全部标记；不计 attemptCount、清错',
        () async {
      final store = newStore();
      await _seed(store, entryId: 'e1', covered: true,
          favoriteFolder: '夹A', favoriteType: 0);
      await _seed(store, entryId: 'e2', covered: false,
          favoriteFolder: '夹B', favoriteType: _type);
      await _seed(store, entryId: 'e3', covered: true,
          favoriteFolder: '夹C', favoriteType: 9);
      // 先给 e2 记一条失败：同步成功后清错、attemptCount 保持 1（不再 +1）。
      await store.recordFailure(
        rootPath: _rootA,
        entryId: 'e2',
        outcome: VeneraMatchOutcome.failed,
        message: '旧失败',
      );

      // folder 与 type 都命中不了任何行 → 走 c 层（仅 target），3 行全标。
      final result = await _detailed(
        store,
        folder: '不存在的夹',
        type: 42,
        metaTitle: '歧义标题',
      );
      expect(result.marked, 3);
      expect(result.tier, VeneraFavoriteIdentityMatchTier.targetOnly);
      expect(result.usedFallback, isTrue);

      for (final id in <String>['e1', 'e2', 'e3']) {
        final entry = await store.entry(rootPath: _rootA, entryId: id);
        expect(entry, isNotNull, reason: id);
        expect(entry!.state, VeneraMatchState.matched, reason: id);
        expect(entry.matchVia, VeneraMatchVia.favoriteUpdate, reason: id);
        expect(entry.matchedSourceKey, 'jm', reason: id);
        expect(entry.matchedTarget, _target, reason: id);
        expect(entry.matchedComicId, _target, reason: id);
        expect(entry.similarity, isNull, reason: id);
        expect(entry.lastErrorKind, isNull, reason: id);
        expect(entry.lastErrorMessage, isNull, reason: id);
        expect(entry.matchedAt, isNotNull, reason: id);
        expect(entry.matchedMeta!.title, '歧义标题', reason: id);
        expect(entry.attemptCount, id == 'e2' ? 1 : 0,
            reason: '同步不是匹配尝试：保持原计数，不 +1（$id）');
      }
      expect(await store.counts(rootPath: _rootA), <VeneraMatchState, int>{
        VeneraMatchState.covered: 0,
        VeneraMatchState.uncovered: 0,
        VeneraMatchState.matched: 3,
        VeneraMatchState.ignored: 0,
      });
      // 再调一次（同身份）→ 幂等 0；同 target 已有 matched 行 → 不算未命中。
      final again = await _detailed(store, folder: '不存在的夹', type: 42);
      expect(again.marked, 0);
      expect(again.tier, isNull);
      expect(again.isMiss, isFalse);
      expect(again.isAlreadyHandled, isTrue);
      expect(again.miss!.sameTargetRows, 3);
      expect(again.miss!.sameTargetMatchedRows, 3);
      expect(again.miss!.sameTargetIgnoredRows, 0);
      expect(again.miss!.pendingRowsInRoot, 0);
    });

    test('放宽层也不动已 matched / ignored 的行：只标待匹配行；同 target 全已处理时返回 0 且 isAlreadyHandled',
        () async {
      final store = newStore();
      await _seed(store, entryId: 'e-manual', covered: true,
          favoriteFolder: '夹M', favoriteType: 0);
      await _seed(store, entryId: 'e-ignored', covered: true,
          favoriteFolder: '夹I', favoriteType: 0);
      await store.markMatched(
        rootPath: _rootA,
        entryId: 'e-manual',
        matchedSourceKey: 'jm',
        matchedTarget: 'manual-target',
        matchedComicId: 'manual-id',
        matchVia: VeneraMatchVia.manual,
        matchedMetaJson: _meta(title: '手动标题'),
      );
      await store.markIgnored(rootPath: _rootA, entryId: 'e-ignored');
      final manualBefore = await store.entry(rootPath: _rootA, entryId: 'e-manual');
      final ignoredBefore = await store.entry(rootPath: _rootA, entryId: 'e-ignored');

      // folder / type 都对不上 → 走 c 层；同 target 两行都不在待匹配档 → 0 行。
      final first = await _detailed(store, folder: '别处', type: 42);
      expect(first.marked, 0);
      expect(first.tier, isNull);
      expect(first.matched, isFalse);
      expect(first.isMiss, isFalse, reason: '同 target 有已处理行，不是未命中');
      expect(first.isAlreadyHandled, isTrue);
      expect(first.miss!.sameTargetRows, 2);
      expect(first.miss!.sameTargetMatchedRows, 1);
      expect(first.miss!.sameTargetIgnoredRows, 1);
      expect(first.miss!.pendingRowsInRoot, 0);
      expect(first.miss!.totalRowsInRoot, 2);

      final manualAfter = await store.entry(rootPath: _rootA, entryId: 'e-manual');
      expect(manualAfter!.state, VeneraMatchState.matched);
      expect(manualAfter.matchVia, VeneraMatchVia.manual);
      expect(manualAfter.matchedTarget, 'manual-target');
      expect(manualAfter.matchedMeta!.title, '手动标题');
      expect(manualAfter.updatedAt, manualBefore!.updatedAt,
          reason: '已 matched 行完全不被触碰');
      final ignoredAfter = await store.entry(rootPath: _rootA, entryId: 'e-ignored');
      expect(ignoredAfter!.state, VeneraMatchState.ignored);
      expect(ignoredAfter.matchVia, isNull);
      expect(ignoredAfter.updatedAt, ignoredBefore!.updatedAt,
          reason: 'ignored 行完全不被触碰');

      // 再加一条仅 target 相同的待匹配行 → c 层只标它，已处理的两行仍不动。
      await _seed(store, entryId: 'e-pending', covered: true,
          favoriteFolder: '夹P', favoriteType: 9);
      final second = await _detailed(store, folder: '别处', type: 42);
      expect(second.marked, 1);
      expect(second.tier, VeneraFavoriteIdentityMatchTier.targetOnly);
      expect((await store.entry(rootPath: _rootA, entryId: 'e-pending'))!.state,
          VeneraMatchState.matched);
      expect((await store.entry(rootPath: _rootA, entryId: 'e-manual'))!.matchVia,
          VeneraMatchVia.manual);
      expect((await store.entry(rootPath: _rootA, entryId: 'e-manual'))!.matchedTarget,
          'manual-target');
      expect((await store.entry(rootPath: _rootA, entryId: 'e-ignored'))!.state,
          VeneraMatchState.ignored);
      expect((await store.entry(rootPath: _rootA, entryId: 'e-ignored'))!.matchVia,
          isNull);
    });

    test('放宽 c 仍按根隔离：另一暂存根下同 target 的待匹配行不动', () async {
      final store = newStore();
      await _seed(store, entryId: 'e-a', covered: true,
          root: _rootA, favoriteFolder: '夹A', favoriteType: 0);
      await _seed(store, entryId: 'e-b', covered: true,
          root: _rootB, favoriteFolder: '夹A', favoriteType: 0);

      final result = await _detailed(store, root: _rootA, folder: '别处', type: 42);
      expect(result.marked, 1);
      expect(result.tier, VeneraFavoriteIdentityMatchTier.targetOnly);
      expect((await store.entry(rootPath: _rootA, entryId: 'e-a'))!.state,
          VeneraMatchState.matched);
      expect((await store.entry(rootPath: _rootA, entryId: 'e-b')), isNull,
          reason: 'root B 的行不在 root A 的查询范围');
      expect((await store.entry(rootPath: _rootB, entryId: 'e-b'))!.state,
          VeneraMatchState.covered);
      expect((await store.counts(rootPath: _rootB))[VeneraMatchState.matched], 0);
    });

    test('未命中断言：tier=null、isMiss、同 target 0 条、本根待匹配 / 总行数正确', () async {
      final store = newStore();
      await _seed(store, entryId: 'e-other-target', covered: true, favoriteTarget: '999');
      await _seed(store, entryId: 'e-ignored', covered: true, favoriteTarget: '888');
      await store.markIgnored(rootPath: _rootA, entryId: 'e-ignored');

      final result = await _detailed(store);
      expect(result.marked, 0);
      expect(result.tier, isNull);
      expect(result.matched, isFalse);
      expect(result.usedFallback, isFalse);
      expect(result.isMiss, isTrue);
      expect(result.isAlreadyHandled, isFalse);
      final miss = result.miss!;
      expect(miss.sameTargetRows, 0);
      expect(miss.sameTargetMatchedRows, 0);
      expect(miss.sameTargetIgnoredRows, 0);
      expect(miss.pendingRowsInRoot, 1);
      expect(miss.totalRowsInRoot, 2);
      expect(miss.hasNoSameTargetRow, isTrue);
      expect(miss.isAlreadyHandled, isFalse);
      // 待匹配行没有被误标。
      expect((await store.entry(rootPath: _rootA, entryId: 'e-other-target'))!.state,
          VeneraMatchState.covered);
      expect(await store.counts(rootPath: _rootA), <VeneraMatchState, int>{
        VeneraMatchState.covered: 1,
        VeneraMatchState.uncovered: 0,
        VeneraMatchState.matched: 0,
        VeneraMatchState.ignored: 1,
      });
    });

    test('Detailed 空输入：返回 empty（tier / miss 都是 null，不算未命中），不建库', () async {
      final dbPath = p.join(workspace.path, 'empty-detailed.db');
      final store = VeneraMatchStore(dbPath: dbPath);
      for (final args in <(String, String, String)>[
        ('', _folder, _target),
        (_rootA, '  ', _target),
        (_rootA, _folder, '  '),
      ]) {
        final result = await _detailed(
          store,
          root: args.$1,
          folder: args.$2,
          target: args.$3,
        );
        expect(result.marked, 0);
        expect(result.tier, isNull);
        expect(result.miss, isNull);
        expect(result.matched, isFalse);
        expect(result.isMiss, isFalse);
        expect(result.isAlreadyHandled, isFalse);
      }
      expect(File(dbPath).existsSync(), isFalse);
    });
  });

  group('VeneraFavoriteUpdateMatchSync', () {
    Future<int> call(
      VeneraMatchStore store, {
      Future<String?> Function()? readRoot,
    }) {
      return VeneraFavoriteUpdateMatchSync(
        store: store,
        readRoot: readRoot ?? () async => _rootA,
      ).syncAfterFavoriteUpdate(
        folder: _folder,
        favoriteTarget: _target,
        favoriteType: _type,
        matchedSourceKey: 'jm',
        matchedTarget: _target,
        matchedComicId: _target,
        matchedMetaJson: _meta(),
        favoriteWriteState: VeneraFavoriteWriteState.unchanged,
      );
    }

    Future<VeneraFavoriteUpdateSyncResult> callDetailed(
      VeneraMatchStore store, {
      String folder = _folder,
      int type = _type,
      Future<String?> Function()? readRoot,
    }) {
      return VeneraFavoriteUpdateMatchSync(
        store: store,
        readRoot: readRoot ?? () async => _rootA,
      ).syncAfterFavoriteUpdateDetailed(
        folder: folder,
        favoriteTarget: _target,
        favoriteType: type,
        matchedSourceKey: 'jm',
        matchedTarget: _target,
        matchedComicId: _target,
        matchedMetaJson: _meta(),
        favoriteWriteState: VeneraFavoriteWriteState.unchanged,
      );
    }

    test('正常标记：按收藏身份命中并写入 favorableWriteState / via', () async {
      final store = newStore();
      await _seed(store, entryId: 'e1', covered: false);
      final marked = await call(store);
      expect(marked, 1);
      final entry = await store.entry(rootPath: _rootA, entryId: 'e1');
      expect(entry!.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.favoriteUpdate);
      expect(entry.favoriteWriteState, VeneraFavoriteWriteState.unchanged);
    });

    test('暂存根为空：返回 0，不建匹配库、不抛', () async {
      final dbPath = p.join(workspace.path, 'no-root-store.db');
      final store = VeneraMatchStore(dbPath: dbPath);
      final marked = await call(store, readRoot: () async => null);
      expect(marked, 0);
      final blank = await call(store, readRoot: () async => '   ');
      expect(blank, 0);
      expect(File(dbPath).existsSync(), isFalse);
    });

    test('读根抛异常：吞掉返回 0', () async {
      final store = newStore();
      await _seed(store, entryId: 'e1', covered: true);
      final marked = await call(
        store,
        readRoot: () async => throw StateError('prefs 不可用'),
      );
      expect(marked, 0);
      expect(
        (await store.entry(rootPath: _rootA, entryId: 'e1'))!.state,
        VeneraMatchState.covered,
      );
    });

    // ── 124.18 详细结果（命中层级 / 未命中诊断） ──────────────────────────

    test('Detailed：放宽命中带层级；再调一次幂等 0（isAlreadyHandled，不是未命中）',
        () async {
      final store = newStore();
      await _seed(store, entryId: 'e1', covered: true,
          favoriteFolder: '别的夹', favoriteType: _type);

      final first = await callDetailed(store);
      expect(first.marked, 1);
      expect(first.matched, isTrue);
      expect(first.tier, VeneraFavoriteIdentityMatchTier.targetAndType);
      expect(first.usedFallback, isTrue);
      expect(first.isMiss, isFalse);
      expect(first.isAlreadyHandled, isFalse);
      expect(first.noRoot, isFalse);
      expect(first.failed, isFalse);
      expect(first.match!.marked, 1);
      expect(first.match!.tier, VeneraFavoriteIdentityMatchTier.targetAndType);

      final second = await callDetailed(store);
      expect(second.marked, 0);
      expect(second.matched, isFalse);
      expect(second.tier, isNull);
      expect(second.usedFallback, isFalse);
      expect(second.isMiss, isFalse, reason: '同 target 行已 matched → 幂等 0，不算未命中');
      expect(second.isAlreadyHandled, isTrue);
      expect(second.match!.miss!.sameTargetRows, 1);
      expect(second.match!.miss!.sameTargetMatchedRows, 1);
      expect(second.match!.miss!.sameTargetIgnoredRows, 0);
      expect(second.match!.miss!.pendingRowsInRoot, 0);
    });

    test('Detailed：空根 → noRoot、异常 → failed；都不算未命中，不建库', () async {
      final dbPath = p.join(workspace.path, 'no-root-detailed.db');
      final store = VeneraMatchStore(dbPath: dbPath);

      final noRoot = await callDetailed(store, readRoot: () async => null);
      expect(noRoot.marked, 0);
      expect(noRoot.noRoot, isTrue);
      expect(noRoot.failed, isFalse);
      expect(noRoot.match, isNull);
      expect(noRoot.tier, isNull);
      expect(noRoot.isMiss, isFalse);
      expect(noRoot.isAlreadyHandled, isFalse);

      final blank = await callDetailed(store, readRoot: () async => '   ');
      expect(blank.noRoot, isTrue);
      expect(blank.isMiss, isFalse);
      expect(File(dbPath).existsSync(), isFalse, reason: '空根不碰匹配库');

      await _seed(store, entryId: 'e1', covered: true);
      final failed = await callDetailed(
        store,
        readRoot: () async => throw StateError('prefs 不可用'),
      );
      expect(failed.marked, 0);
      expect(failed.failed, isTrue);
      expect(failed.noRoot, isFalse);
      expect(failed.match, isNull);
      expect(failed.isMiss, isFalse, reason: '异常已由调用方 catch 记日志，不在未命中口径里');
      expect(failed.isAlreadyHandled, isFalse);
      expect((await store.entry(rootPath: _rootA, entryId: 'e1'))!.state,
          VeneraMatchState.covered);
    });

    test('Detailed：真未命中 → isMiss，诊断同 target 0 条 / 本根待匹配 1 条', () async {
      final store = newStore();
      await _seed(store, entryId: 'e1', covered: true, favoriteTarget: '999');
      await _seed(store, entryId: 'e2', covered: false, favoriteTarget: '888');

      final result = await callDetailed(store);
      expect(result.marked, 0);
      expect(result.tier, isNull);
      expect(result.isMiss, isTrue);
      expect(result.isAlreadyHandled, isFalse);
      final miss = result.match!.miss!;
      expect(miss.sameTargetRows, 0);
      expect(miss.sameTargetMatchedRows, 0);
      expect(miss.sameTargetIgnoredRows, 0);
      expect(miss.pendingRowsInRoot, 2);
      expect(miss.totalRowsInRoot, 2);
    });

    test('Detailed：同 target 行已 ignored → 0 行且 isAlreadyHandled（不算未命中）', () async {
      final store = newStore();
      await _seed(store, entryId: 'e1', covered: true);
      await store.markIgnored(rootPath: _rootA, entryId: 'e1');

      final result = await callDetailed(store);
      expect(result.marked, 0);
      expect(result.isMiss, isFalse);
      expect(result.isAlreadyHandled, isTrue);
      final miss = result.match!.miss!;
      expect(miss.sameTargetRows, 1);
      expect(miss.sameTargetMatchedRows, 0);
      expect(miss.sameTargetIgnoredRows, 1);
      expect(miss.pendingRowsInRoot, 0);
      expect(miss.totalRowsInRoot, 1);
    });
  });

  group('updateLocalFavoritesCardInfo → 匹配队列同步（端到端）', () {
    final manager = LocalFavoritesManager();
    final savedPaths = PathProviderPlatform.instance;
    final savedMode = managedDataSourceMode;
    final savedRecording = LogManager.recordingEnabled;
    late Directory dataRoot;

    ComicSource installJmSource() {
      final source = ComicSource.named(
        key: 'jm',
        name: 'JM 更新测试源',
        requiresLogin: false,
        favoriteData: FavoriteData(
          key: 'jm',
          title: 'JM 收藏',
          loadComic: (page, [folder]) async => const Res<List<BaseComic>>([]),
          // 生产新路径不调它；只要非空让「支持更新」判定通过即可。
          loadComicInfo: (target) async => throw StateError('不应走 legacy 取详情'),
        ),
      );
      ComicSource.sources.add(source);
      return source;
    }

    FavoriteItem jmItem() => FavoriteItem(
          target: _target,
          name: '旧标题',
          coverPath: 'https://x.invalid/old-cover.jpg',
          author: '旧作者',
          type: FavoriteType.jm,
          tags: const <String>['旧标签'],
        );

    Future<OnlineDetailInfo?> detailFetcher(
      String sourceKey,
      String target,
    ) async {
      return OnlineDetailInfo(
        sourceKey: sourceKey,
        target: target,
        tags: const <String>['新标签A', '123', '新标签A', '新标签B'],
        fetchedAt: DateTime.now(),
        title: '新标题',
        author: '新作者',
        coverPath: 'https://x.invalid/new-cover.jpg',
        uploader: '新上传者',
        subTitle: '新副标题',
      );
    }

    /// 在日志开启状态下跑 [action]，返回期间新增的「同步匹配队列」相关日志
    /// （`LocalFavoriteUpdate` 标题 + 含「同步匹配队列」；`setUpAll` 默认关了记录）。
    Future<List<Log>> captureSyncLogs(Future<void> Function() action) async {
      final saved = LogManager.recordingEnabled;
      LogManager.recordingEnabled = true;
      LogManager.clear();
      try {
        await action();
        return LogManager.logs
            .where((log) =>
                log.title == 'LocalFavoriteUpdate' &&
                log.content.contains('同步匹配队列'))
            .toList(growable: false);
      } finally {
        LogManager.recordingEnabled = saved;
        LogManager.clear();
      }
    }

    setUpAll(() async {
      configureCoverLifecycleSqlite();
      workspace = await Directory.systemTemp.createTemp('pk_fav_update_hook_');
      PathProviderPlatform.instance = _Paths(workspace.path);
      await App.init(dataPathOverride: '${workspace.path}/data');
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      LogManager.recordingEnabled = false;
    });

    tearDownAll(() async {
      await closeCoverLifecycleFixture();
      setManagedDataRootOverride(null);
      setManagedDataSourceMode(savedMode);
      PathProviderPlatform.instance = savedPaths;
      LogManager.recordingEnabled = savedRecording;
      try {
        await workspace.delete(recursive: true);
      } catch (_) {
        // Windows 偶发临时目录占用；不影响结论。
      }
    });

    setUp(() async {
      clearOnlineDetailInfoCache();
      // 每个用例一份干净的匹配库（生产单例的 dbPath 在 App.dataPath 下）。
      final dbFile = File(p.join(App.dataPath, VeneraMatchStore.fileName));
      if (dbFile.existsSync()) dbFile.deleteSync();
      dataRoot = await Directory(p.join(workspace.path, 'case-${serial++}'))
          .create();
      setManagedDataRootOverride(dataRoot.path);
      await LocalFavoriteGroupService.instance.debugReset();
      await LocalFavoriteGroupService.instance.init(
        dataRoots: <String>[dataRoot.path],
        groupRootPath: p.join(dataRoot.path, 'groups'),
        contextIndexDirectory: p.join(dataRoot.path, 'pending-context'),
      );
      await manager.init(dataRoots: <String>[dataRoot.path]);
      await manager.createFolder(_folder);
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    tearDown(() async {
      await LocalFavoriteGroupService.instance.dispose();
      await manager.dispose();
      await LocalFavoriteGroupService.instance.debugReset();
      ComicSource.sources.removeWhere((s) => s.key == 'jm');
      if (await File(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'))
          .exists()) {
        await closeCoverLifecycleFixture();
      }
    });

    test('更新成功 → 同一收藏的待匹配行变 matched；meta / via / 写回状态齐全', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: _rootA,
      });
      final source = installJmSource();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic(_folder, jmItem());
      final stored = manager.getAllComics(_folder).single;

      final store = VeneraMatchStore.instance;
      await _seed(store, entryId: 'e1', covered: true);

      final report = await updateLocalFavoritesCardInfo(
        _folder,
        explicitComics: <FavoriteItem>[stored],
        onlineDetailInfoFetcher: detailFetcher,
      );
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);

      final entry = await store.entry(rootPath: _rootA, entryId: 'e1');
      expect(entry, isNotNull);
      expect(entry!.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.favoriteUpdate);
      expect(entry.matchedSourceKey, 'jm');
      expect(entry.matchedTarget, _target);
      expect(entry.matchedComicId, _target);
      expect(entry.favoriteWriteState, VeneraFavoriteWriteState.updated);
      expect(entry.attemptCount, 0);
      final meta = entry.matchedMeta!;
      expect(meta.title, '新标题');
      expect(meta.author, '新作者');
      expect(meta.cover, 'https://x.invalid/new-cover.jpg');
      expect(meta.tags, <String>['新标签A', '新标签B']);
      expect(meta.sourceName, 'jm');
      expect(entry.hasReplayInput, isTrue, reason: '快照齐全，warm-up 回放能补写 download 行');

      final after = manager.getAllComics(_folder).single;
      expect(after.name, '新标题');
      expect(after.author, '新作者');
      expect(after.coverPath, 'https://x.invalid/new-cover.jpg');
      expect(after.tags, <String>['新标签A', '新标签B']);
    });

    test('已是最新（unchanged）也同步已匹配，favorite_write_state=unchanged',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: _rootA,
      });
      final source = installJmSource();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic(_folder, jmItem());
      final stored = manager.getAllComics(_folder).single;

      final store = VeneraMatchStore.instance;
      // 第一次更新：写库 + 标 matched。
      final first = await updateLocalFavoritesCardInfo(
        _folder,
        explicitComics: <FavoriteItem>[stored],
        onlineDetailInfoFetcher: detailFetcher,
      );
      expect(first.updated, 1, reason: 'firstError=${first.firstErrorMessage}');
      await _seed(store, entryId: 'e1', covered: true);

      // 第二次同详情：库内已一致 → unchanged（幂等成功）。
      final latest = manager.getAllComics(_folder).single;
      final second = await updateLocalFavoritesCardInfo(
        _folder,
        explicitComics: <FavoriteItem>[latest],
        onlineDetailInfoFetcher: detailFetcher,
      );
      expect(second.unchanged, 1, reason: 'firstError=${second.firstErrorMessage}');
      expect(second.updated, 0);

      final entry = await store.entry(rootPath: _rootA, entryId: 'e1');
      expect(entry!.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.favoriteUpdate);
      expect(entry.favoriteWriteState, VeneraFavoriteWriteState.unchanged);
    });

    test('已 matched 的行不被更新信息改写（手动指定保留）', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: _rootA,
      });
      final source = installJmSource();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic(_folder, jmItem());
      final stored = manager.getAllComics(_folder).single;

      final store = VeneraMatchStore.instance;
      await _seed(store, entryId: 'e1', covered: true);
      await store.markMatched(
        rootPath: _rootA,
        entryId: 'e1',
        matchedSourceKey: 'jm',
        matchedTarget: 'manual-target',
        matchedComicId: 'manual-id',
        matchVia: VeneraMatchVia.manual,
        matchedMetaJson: _meta(title: '手动标题'),
        favoriteWriteState: VeneraFavoriteWriteState.skipped,
      );

      final report = await updateLocalFavoritesCardInfo(
        _folder,
        explicitComics: <FavoriteItem>[stored],
        onlineDetailInfoFetcher: detailFetcher,
      );
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');

      final entry = await store.entry(rootPath: _rootA, entryId: 'e1');
      expect(entry!.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.manual);
      expect(entry.matchedTarget, 'manual-target');
      expect(entry.matchedComicId, 'manual-id');
      expect(entry.matchedMeta!.title, '手动标题');
      expect(entry.favoriteWriteState, VeneraFavoriteWriteState.skipped);
    });

    test('暂存根为空（没导入过 venera）：更新照常成功，不建匹配库、不报错',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final source = installJmSource();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic(_folder, jmItem());
      final stored = manager.getAllComics(_folder).single;

      final report = await updateLocalFavoritesCardInfo(
        _folder,
        explicitComics: <FavoriteItem>[stored],
        onlineDetailInfoFetcher: detailFetcher,
      );
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');
      expect(report.failed, 0);
      expect(
        File(p.join(App.dataPath, VeneraMatchStore.fileName)).existsSync(),
        isFalse,
        reason: '空根直接跳过，不碰匹配库',
      );
      expect(manager.getAllComics(_folder).single.name, '新标题');
    });

    test('自动更新默认 runner 成功 → 同样同步 matched（124.2 链路）', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: _rootA,
      });
      final source = installJmSource();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic(_folder, jmItem());
      final stored = manager.getAllComics(_folder).single;
      final store = VeneraMatchStore.instance;
      await _seed(store, entryId: 'e1', covered: false);

      // 默认 runner 不能注入 fetcher：先写进统一详情缓存，让生产链路命中缓存
      // 拿到这份「新详情」（等于一次成功的详情取数，不联网）。
      putOnlineDetailInfo(
        OnlineDetailInfo(
          sourceKey: 'jm',
          target: _target,
          tags: const <String>['新标签A', '新标签B'],
          fetchedAt: DateTime.now(),
          title: '新标题',
          author: '新作者',
          coverPath: 'https://x.invalid/new-cover.jpg',
        ),
      );

      final report = await defaultLocalFavoriteAutoUpdateRunner(_folder, stored);
      expect(report.updated, 1, reason: 'firstError=${report.firstErrorMessage}');

      final entry = await store.entry(rootPath: _rootA, entryId: 'e1');
      expect(entry!.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.favoriteUpdate);
      expect(entry.favoriteWriteState, VeneraFavoriteWriteState.updated);
      expect(entry.matchedMeta!.title, '新标题');
    });

    test('syncVeneraMatchAfterFavoriteInfoUpdate 直接调用：无根 / 无行都返回 false 不抛',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final item = jmItem();
      final withoutRoot = await syncVeneraMatchAfterFavoriteInfoUpdate(
        folder: _folder,
        comic: item,
        detailSourceKey: 'jm',
      );
      expect(withoutRoot, isFalse);

      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: _rootA,
      });
      final noRows = await syncVeneraMatchAfterFavoriteInfoUpdate(
        folder: _folder,
        comic: item,
        detailSourceKey: 'jm',
      );
      expect(noRows, isFalse);
    });

    // ── 124.18 日志与真机场景 ────────────────────────────────────────────

    test('日志：真正未命中记一条 warning（含 folder / target / type 与本根待匹配数）；连续相同调用不刷屏',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: _rootA,
      });
      final store = VeneraMatchStore.instance;
      // 根里有 1 条待匹配，但 target 对不上 → 收藏线索与匹配行对不上（真未命中）。
      await _seed(store, entryId: 'e-other', covered: true, favoriteTarget: '999');

      final item = jmItem();
      final logs = await captureSyncLogs(() async {
        expect(
          await syncVeneraMatchAfterFavoriteInfoUpdate(
            folder: _folder,
            comic: item,
            detailSourceKey: 'jm',
          ),
          isFalse,
        );
        // 第二次相同调用（例如页面幂等补调）：内容完全一致 → LogManager 相邻去重，
        // 不会因自动更新链路多调一次就刷出两条未命中。
        expect(
          await syncVeneraMatchAfterFavoriteInfoUpdate(
            folder: _folder,
            comic: item,
            detailSourceKey: 'jm',
          ),
          isFalse,
        );
      });
      final warnings =
          logs.where((log) => log.level == LogLevel.warning).toList();
      expect(warnings, hasLength(1), reason: '每次更新一条；连续相同未命中不刷屏');
      final content = warnings.single.content;
      expect(content, contains('未命中'));
      expect(content, contains('folder=$_folder'));
      expect(content, contains('target=$_target'));
      expect(content, contains('type=$_type'));
      expect(content, contains('本根待匹配 1 条'));
      expect(content, contains('共 1 条'));
      expect(content, contains('同 target 0 条'));
      expect(logs.where((log) => log.level == LogLevel.info), isEmpty);
      // 待匹配行没有被误标。
      expect((await store.entry(rootPath: _rootA, entryId: 'e-other'))!.state,
          VeneraMatchState.covered);
    });

    test('日志：兼容命中记一条 info（含层级 / 条数 / folder / target / type），不记 warning',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: _rootA,
      });
      final store = VeneraMatchStore.instance;
      // folder 与 type 都与更新信息传入的对不上 → 走 c 层（仅 target），两行全标。
      await _seed(store, entryId: 'e1', covered: true,
          favoriteFolder: '别的夹', favoriteType: 0);
      await _seed(store, entryId: 'e2', covered: false,
          favoriteFolder: '另一个夹', favoriteType: 9);

      final logs = await captureSyncLogs(() async {
        expect(
          await syncVeneraMatchAfterFavoriteInfoUpdate(
            folder: _folder,
            comic: jmItem(),
            detailSourceKey: 'jm',
          ),
          isTrue,
        );
      });
      expect(logs.where((log) => log.level == LogLevel.warning), isEmpty);
      final infos = logs.where((log) => log.level == LogLevel.info).toList();
      expect(infos, hasLength(1));
      final content = infos.single.content;
      expect(content, contains('仅按 target 兼容命中'));
      expect(content, contains('2 条'));
      expect(content, contains('folder=$_folder'));
      expect(content, contains('target=$_target'));
      expect(content, contains('type=$_type'));
      for (final id in <String>['e1', 'e2']) {
        expect((await store.entry(rootPath: _rootA, entryId: id))!.state,
            VeneraMatchState.matched, reason: id);
      }
    });

    test('日志：精确命中不记；随后补调（幂等 0）也不记未命中 warning', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: _rootA,
      });
      final store = VeneraMatchStore.instance;
      await _seed(store, entryId: 'e1', covered: true);
      final item = jmItem();

      final logs = await captureSyncLogs(() async {
        expect(
          await syncVeneraMatchAfterFavoriteInfoUpdate(
            folder: _folder,
            comic: item,
            detailSourceKey: 'jm',
          ),
          isTrue,
        );
        expect(
          await syncVeneraMatchAfterFavoriteInfoUpdate(
            folder: _folder,
            comic: item,
            detailSourceKey: 'jm',
          ),
          isFalse,
          reason: '第二次幂等 0',
        );
      });
      expect(logs, isEmpty, reason: '精确命中是常态成功、幂等 0 不是未命中，都不记');
      final entry = await store.entry(rootPath: _rootA, entryId: 'e1');
      expect(entry!.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.favoriteUpdate);
    });

    test('日志：同 target 行已被忽略（0 行）不记未命中 warning', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: _rootA,
      });
      final store = VeneraMatchStore.instance;
      await _seed(store, entryId: 'e1', covered: true);
      await store.markIgnored(rootPath: _rootA, entryId: 'e1');

      final logs = await captureSyncLogs(() async {
        expect(
          await syncVeneraMatchAfterFavoriteInfoUpdate(
            folder: _folder,
            comic: jmItem(),
            detailSourceKey: 'jm',
          ),
          isFalse,
        );
      });
      expect(logs, isEmpty);
      expect((await store.entry(rootPath: _rootA, entryId: 'e1'))!.state,
          VeneraMatchState.ignored);
    });

    test('日志：空暂存根（没导入过 venera）不记未命中 warning', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final logs = await captureSyncLogs(() async {
        expect(
          await syncVeneraMatchAfterFavoriteInfoUpdate(
            folder: _folder,
            comic: jmItem(),
            detailSourceKey: 'jm',
          ),
          isFalse,
        );
      });
      expect(logs, isEmpty);
    });

    test('端到端（124.18 真机场景）：folder / type 对不上但 target 相同 → 更新成功即标 matched，并记兼容命中 info',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: _rootA,
      });
      final source = installJmSource();
      addTearDown(() => ComicSource.sources.remove(source));
      await manager.addComic(_folder, jmItem());
      final stored = manager.getAllComics(_folder).single;

      final store = VeneraMatchStore.instance;
      await _seed(store, entryId: 'e1', covered: true,
          favoriteFolder: '别的夹', favoriteType: 0);
      await _seed(store, entryId: 'e2', covered: false,
          favoriteFolder: '另一个夹', favoriteType: 9);

      final logs = await captureSyncLogs(() async {
        final report = await updateLocalFavoritesCardInfo(
          _folder,
          explicitComics: <FavoriteItem>[stored],
          onlineDetailInfoFetcher: detailFetcher,
        );
        expect(report.updated, 1,
            reason: 'firstError=${report.firstErrorMessage}');
        expect(report.failed, 0);
      });

      for (final id in <String>['e1', 'e2']) {
        final entry = await store.entry(rootPath: _rootA, entryId: id);
        expect(entry, isNotNull, reason: id);
        expect(entry!.state, VeneraMatchState.matched, reason: id);
        expect(entry.matchVia, VeneraMatchVia.favoriteUpdate, reason: id);
        expect(entry.favoriteWriteState, VeneraFavoriteWriteState.updated,
            reason: id);
        expect(entry.matchedMeta!.title, '新标题', reason: id);
      }
      final infos = logs.where((log) => log.level == LogLevel.info).toList();
      expect(infos, hasLength(1));
      expect(infos.single.content, contains('仅按 target 兼容命中'));
      expect(infos.single.content, contains('2 条'));
      expect(logs.where((log) => log.level == LogLevel.warning), isEmpty);

      // 收藏页自动更新成功分支的幂等补调（再调一次）：0 行、不误报未命中。
      final again = await captureSyncLogs(() async {
        expect(
          await syncVeneraMatchAfterFavoriteInfoUpdate(
            folder: _folder,
            comic: stored,
            detailSourceKey: 'jm',
          ),
          isFalse,
        );
      });
      expect(again, isEmpty);
    });
  });
}
