// JS 收藏「下载 id 候选」与「JS 批量目标识别」的定向测试（116 号计划 P0 步骤 5-C）。
//
// 走真实 `FavoriteItem.candidateDownloadIds()` / `resolveJsFavoriteBatchTarget`，
// 用 `JsSources.load()` 装载真实安装索引（临时目录），不放网络、不建引擎。
//
// 锁住：
// 1. `js:` 包装与裸 target + type 反查两种形态都能补 `js_<sha256>`，且候选 first 不变；
// 2. 跨源同名 / 内置 Komiic、Pixiv、copyManga 与同名 JS 源共存时不误认、不误加哈希；
// 3. `ikmmh` / `baozi` 旧 hash 不被误排除；未装同名 JS 源时不猜。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('js_batch_cand_');
    // 每个用例从「未装载任何源」开始：`resetStoreForTesting` 不会清
    // `installedSourceNames`（它只在下一次 `load()` 的 _commitIndex 被替换），
    // 不重新 load 空索引会把上一个用例的安装列表带进来。
    await JsSources.load(dataPath: temp, initJs: '// 测试用 init.js');
    ComicSourceTypeRegistry.invalidateCaches();
  });

  tearDown(() async {
    JsSources.resetStoreForTesting();
    ComicSourceTypeRegistry.invalidateCaches();
    try {
      await temp.delete(recursive: true);
    } catch (_) {
      // Windows 偶发临时目录占用；不影响结论。
    }
  });

  JsSourceRecord record(String key, String name) => JsSourceRecord(
        key: key,
        name: name,
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      );

  Future<void> writeIndex(List<JsSourceRecord> records) async {
    final dir = Directory(p.join(temp.path, 'js_sources'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'installations.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'version': 1,
        'sources': <String, Object?>{
          for (final r in records) r.key: r.toJson(),
        },
      }),
    );
  }

  /// 真实装载索引（`installedSourceNames` 由 `load()` 的 `_commitIndex` 刷新）。
  Future<void> load(List<JsSourceRecord> records) async {
    await writeIndex(records);
    await JsSources.load(dataPath: temp, initJs: '// 测试用 init.js');
    ComicSourceTypeRegistry.invalidateCaches();
  }

  FavoriteItem item(String target, int type, {String name = 'Fixture'}) =>
      FavoriteItem(
        target: target,
        name: name,
        coverPath: '',
        author: '',
        type: FavoriteType(type),
        tags: const <String>[],
      );

  String jsId(String jsKey, String comicId) =>
      JsComicIdentity('custom_js_$jsKey', comicId).downloadId;

  group('候选哈希与顺序', () {
    test('js: 包装 target：候选追加 js_<hash>，first/旧候选不变；comicIdOfTarget 剥包装', () async {
      await load([record('jstest', 'JS测试源')]);
      final type = 'custom_js_jstest'.hashCode;
      final fav = item('js:custom_js_jstest:work-7', type);
      final candidates = fav.candidateDownloadIds();
      final expected = OnlineDownloadManager.jsDownloadId(
          'custom_js_jstest', 'work-7');

      expect(candidates, contains(expected));
      expect(candidates.first, 'work-7', reason: 'first 必须仍是旧口径的裸作品 id');
      expect(fav.toDownloadId(), 'work-7');
      // 旧候选仍在（原有自定义源前缀形态 + target 本身）。
      expect(candidates, contains('jstest-work-7'));
      expect(candidates, contains('js:custom_js_jstest:work-7'));
      expect(candidates, contains('copy_manga-work-7'));

      // comicIdOfTarget 纯测（P0 步骤 3-1b）。
      expect(JsComicIdentity.comicIdOfTarget('js:custom_js_jstest:work-7'),
          'work-7');
      expect(JsComicIdentity.comicIdOfTarget('work-7'), 'work-7');
      expect(
          JsComicIdentity.comicIdOfTarget(
              'js:custom_js_jstest:https://x.invalid/a:b'),
          'https://x.invalid/a:b',
          reason: '完整 URL 作品 id 的内部冒号必须保留');
      expect(JsComicIdentity.comicIdOfTarget('js:custom_js_jstest:'),
          'js:custom_js_jstest:',
          reason: '残缺包装原样返回（上层按原值查源 → 未装/失败）');
      expect(JsComicIdentity.comicIdOfTarget('  work-7  '), 'work-7');
    });

    test('裸 target + type 反查：已装同名 JS 源才补哈希；未装载/未装不猜、不抛错', () async {
      final type = 'custom_js_jstest'.hashCode;
      final fav = item('work-7', type);
      final expected = jsId('jstest', 'work-7');

      // 未装载索引：没有可反查的 JS 源 → 不新增、不抛错。
      final before = fav.candidateDownloadIds();
      expect(before, isNot(contains(expected)));
      expect(before.first, 'work-7');

      // 装载含 jstest 的真实索引 → 补上哈希候选，first 不变。
      await load([record('jstest', 'JS测试源')]);
      final after = fav.candidateDownloadIds();
      expect(after, contains(expected));
      expect(after.first, 'work-7');
      expect(fav.toDownloadId(), 'work-7');
      expect(after, contains('jstest-work-7'));
    });

    test('跨源同名：js:other 包装 + jstest type 不产生本源哈希；不同源哈希不同', () async {
      await load([
        record('jstest', 'JS测试源'),
        record('other', '另一个源'),
      ]);
      final type = 'custom_js_jstest'.hashCode;
      final fav = item('js:custom_js_other:work-7', type);
      final candidates = fav.candidateDownloadIds();

      expect(candidates, isNot(contains(jsId('jstest', 'work-7'))),
          reason: 'type 是 jstest、包装是 other：不能产生本源哈希');
      expect(candidates, isNot(contains(jsId('other', 'work-7'))),
          reason: '也不能用 other 的源补哈希（不猜）');
      expect(candidates.first, 'work-7');
      // 同裸 id 在不同 sourceKey 下哈希不同。
      expect(jsId('jstest', 'work-7'), isNot(jsId('other', 'work-7')));
    });

    test('裸 jsKey 哈希（storageTypeOf 归一后的真实落库形态）：包装/裸 target 都可识别、可补哈希',
        () async {
      await load([
        record('jstest', 'JS测试源'),
        record('Komiic', 'Komiic 重名 JS 源'),
        record('other', '另一个源'),
      ]);
      // 本地收藏写入时 storageTypeOf 把已装 JS 源的 type 归一成裸 jsKey 哈希。
      final bareType = 'jstest'.hashCode;
      expect(ComicSourceTypeRegistry.storageTypeOf(
              SourceTypeDomain.favorite, 'custom_js_jstest'.hashCode),
          bareType,
          reason: '前提：落库会把 custom_js_jstest 归一成 jstest.hashCode');

      // 应用内收藏读回：归一后的裸 hash + js: 包装。
      final wrapped = item('js:custom_js_jstest:work-7', bareType);
      final wrappedTarget = resolveJsFavoriteBatchTarget(wrapped);
      expect(wrappedTarget, isNotNull,
          reason: '归一后的裸 jsKey 哈希必须被识别为 JS 批量目标');
      expect(wrappedTarget!.sourceKey, 'custom_js_jstest');
      expect(wrappedTarget.comicId, 'work-7');
      expect(wrapped.candidateDownloadIds(), contains(jsId('jstest', 'work-7')));
      expect(wrapped.candidateDownloadIds().first, 'work-7');

      // 已下载页加收藏读回：归一后的裸 hash + 裸 target。
      final bare = item('work-7', bareType);
      final bareTarget = resolveJsFavoriteBatchTarget(bare);
      expect(bareTarget, isNotNull);
      expect(bareTarget!.sourceKey, 'custom_js_jstest');
      expect(bareTarget.comicId, 'work-7');
      expect(bare.candidateDownloadIds(), contains(jsId('jstest', 'work-7')));
      expect(bare.candidateDownloadIds().first, 'work-7');

      // 跨源脏数据（type 归一成 jstest、包装却指向 other）不猜。
      final dirty = item('js:custom_js_other:work-7', bareType);
      expect(resolveJsFavoriteBatchTarget(dirty), isNull);
      expect(dirty.candidateDownloadIds(), isNot(contains(jsId('jstest', 'work-7'))));
      expect(dirty.candidateDownloadIds(), isNot(contains(jsId('other', 'work-7'))));

      // 纯判据：只认已装 JS 源的裸 key 哈希；内置/撞内置旧 hash 仍排除。
      expect(
          ComicSourceTypeRegistry.jsPrefixedSourceKeyForBareHash(
              'jstest'.hashCode),
          'custom_js_jstest');
      expect(
          ComicSourceTypeRegistry.jsPrefixedSourceKeyForBareHash(
              'Komiic'.hashCode),
          isNull);
      expect(ComicSourceTypeRegistry.jsPrefixedSourceKeyForBareHash(8), isNull);
      expect(
          ComicSourceTypeRegistry.jsPrefixedSourceKeyForBareHash(
              'missing'.hashCode),
          isNull);
    });

    test('内置源候选不变：first 与旧候选、顺序保持原样，不追加 JS 哈希', () {
      // Picacg：default 分支的既有候选（target / 历史自定义源前缀）。
      final picacg = item('abc', FavoriteType.picacg.key);
      final picacgCandidates = picacg.candidateDownloadIds();
      expect(picacgCandidates.first, 'abc');
      expect(picacgCandidates, contains('copy_manga-abc'));
      expect(picacgCandidates, contains('Komiic-abc'));

      // JM：first 仍是裸 id，且旧的 'jm<id>' 候选仍在。
      final jm = item('12345', FavoriteType.jm.key);
      final jmCandidates = jm.candidateDownloadIds();
      expect(jmCandidates.first, '12345');
      expect(jmCandidates, contains('jm12345'));
      // 89 §14.16：末尾追加的是「写回身份键」（匹配写回后的 venera 行关联用），
      // 不是 JS 哈希；旧候选顺序不变，也不混入 js_<sha256>。
      expect(jmCandidates.take(2), <String>['12345', 'jm12345']);
      expect(jmCandidates,
          contains(favoriteDownloadWritebackKey('jm', '12345')));
      expect(jmCandidates.any((id) => id.startsWith('js_')), isFalse,
          reason: '内置 JM 候选集不应被追加 JS 哈希');

      // Komiic：first 不变，旧候选 komiic<id>/Komiic-<id> 仍在。
      final komiic = item('work-7', FavoriteType.komiic.key);
      final komiicCandidates = komiic.candidateDownloadIds();
      expect(komiicCandidates.first, 'work-7');
      expect(komiicCandidates, contains('komiicwork-7'));
      expect(komiicCandidates, contains('Komiic-work-7'));
      expect(komiicCandidates, isNot(contains(jsId('Komiic', 'work-7'))));

      // 声明式引用目标：仍是 first 为 declarativeLocalId，不混入 JS 哈希。
      const target = 'declarative://install-1/comic-9';
      final declarative = item(target, FavoriteType.jm.key);
      expect(declarative.candidateDownloadIds().first, isNot(contains('js_')));
    });
  });

  group('内置 type / 旧 hash 撞名护栏', () {
    test('isBuiltinOrLegacyFavoriteType：只排内置与撞内置旧 hash；ikmmh/baozi/新 JS 形态不排', () {
      for (final type in <int>[
        0, 1, 2, 3, 4, 6, 7, 8, 9,
        'Komiic'.hashCode,
        'pixiv'.hashCode,
        'copy_manga'.hashCode,
      ]) {
        expect(ComicSourceTypeRegistry.isBuiltinOrLegacyFavoriteType(type), isTrue,
            reason: '应排除：$type');
      }
      for (final type in <int>[
        'ikmmh'.hashCode,
        'baozi'.hashCode,
        'custom_js_Komiic'.hashCode,
        'custom_js_jstest'.hashCode,
        9999,
      ]) {
        expect(ComicSourceTypeRegistry.isBuiltinOrLegacyFavoriteType(type), isFalse,
            reason: '不应排除：$type');
      }
    });

    test('内置 Komiic 与同名 JS 源共存：不误认、不误加 JS 哈希；新 JS 收藏不被误伤', () async {
      await load([
        record('Komiic', 'Komiic 重名 JS 源'),
        record('jstest', 'JS测试源'),
      ]);
      final komiicJsId = jsId('Komiic', 'work-7');

      for (final type in <int>[8, 'Komiic'.hashCode]) {
        for (final target in <String>['work-7', 'js:custom_js_Komiic:work-7']) {
          final fav = item(target, type);
          expect(resolveJsFavoriteBatchTarget(fav), isNull,
              reason: '内置 Komiic（type=$type target=$target）不得走 JS 分派');
          final candidates = fav.candidateDownloadIds();
          expect(candidates, isNot(contains(komiicJsId)),
              reason: '内置 Komiic 不得认领 JS 源下载记录（type=$type target=$target）');
          expect(candidates.first, 'work-7',
              reason: 'first 仍是旧口径（剥掉 js: 包装后的裸作品 id）');
          if (!target.startsWith('js:')) {
            expect(candidates, contains('komiicwork-7'),
                reason: '内置 Komiic 的旧候选仍须在（type=$type）');
          }
        }
      }

      // 新 JS 收藏（custom_js_Komiic 哈希 + js: 包装）不被护栏误伤。
      final newJs = item(
          'js:custom_js_Komiic:work-7', 'custom_js_Komiic'.hashCode);
      final resolved = resolveJsFavoriteBatchTarget(newJs);
      expect(resolved, isNotNull);
      expect(resolved!.sourceKey, 'custom_js_Komiic');
      expect(resolved.comicId, 'work-7');
      expect(newJs.candidateDownloadIds(), contains(komiicJsId));
      expect(newJs.candidateDownloadIds().first, 'work-7');
    });

    test('内置 Pixiv / copyManga 与旧 hash：不误认 JS 源、不误加 JS 哈希', () async {
      await load([
        record('pixiv', 'Pixiv 重名 JS 源'),
        record('copy_manga', '拷贝漫画重名 JS 源'),
        record('Komiic', 'Komiic 重名 JS 源'),
      ]);

      final cases = <(int, String, String)>[
        (9, 'pixiv-1', 'pixiv'),
        (9, 'js:custom_js_pixiv:pixiv-1', 'pixiv'),
        ('pixiv'.hashCode, 'pixiv-1', 'pixiv'),
        (7, 'copy-1', 'copy_manga'),
        (7, 'js:custom_js_copy_manga:copy-1', 'copy_manga'),
        ('copy_manga'.hashCode, 'copy-1', 'copy_manga'),
      ];
      for (final entry in cases) {
        final fav = item(entry.$2, entry.$1);
        expect(resolveJsFavoriteBatchTarget(fav), isNull,
            reason: '内置/旧 hash 收藏不得被 JS 源分流：type=${entry.$1} target=${entry.$2}');
        final candidates = fav.candidateDownloadIds();
        expect(candidates, isNot(contains(jsId(entry.$3, 'pixiv-1'))),
            reason: 'type=${entry.$1} target=${entry.$2}');
        expect(candidates, isNot(contains(jsId(entry.$3, 'copy-1'))),
            reason: 'type=${entry.$1} target=${entry.$2}');
        expect(candidates.first, JsComicIdentity.comicIdOfTarget(entry.$2),
            reason: 'first 仍是旧口径（剥掉 js: 包装后的裸作品 id）');
      }
    });

    test('ikmmh / baozi 旧 hash + 同名 JS 源：可识别、可补候选；未装时不猜', () async {
      final ikType = 'ikmmh'.hashCode;
      final baoType = 'baozi'.hashCode;
      final ikId = jsId('ikmmh', 'work-7');
      final baoId = jsId('baozi', 'work-7');

      // 未装同名 JS 源：不补哈希、不识别（回退旧路径）。
      final beforeIk = item('work-7', ikType);
      expect(beforeIk.candidateDownloadIds(), isNot(contains(ikId)));
      expect(resolveJsFavoriteBatchTarget(beforeIk), isNull);

      await load([
        record('ikmmh', '爱看漫（JS）'),
        record('baozi', '包子漫画（JS）'),
      ]);

      // 已装同名 JS 源：裸 target + 旧 hash → 可识别、可补哈希、first 不变。
      final ikFav = item('work-7', ikType);
      final ikResolved = resolveJsFavoriteBatchTarget(ikFav);
      expect(ikResolved, isNotNull);
      expect(ikResolved!.sourceKey, 'custom_js_ikmmh');
      expect(ikResolved.comicId, 'work-7');
      expect(ikFav.candidateDownloadIds(), contains(ikId));
      expect(ikFav.candidateDownloadIds().first, 'work-7');

      final baoFav = item('work-7', baoType);
      final baoResolved = resolveJsFavoriteBatchTarget(baoFav);
      expect(baoResolved, isNotNull);
      expect(baoResolved!.sourceKey, 'custom_js_baozi');
      expect(baoResolved.comicId, 'work-7');
      expect(baoFav.candidateDownloadIds(), contains(baoId));
      expect(baoFav.candidateDownloadIds().first, 'work-7');

      // 对照：撞内置的旧 hash 仍被护栏排除、不补哈希。
      for (final type in <int>['copy_manga'.hashCode, 'Komiic'.hashCode]) {
        final fav = item('work-7', type);
        expect(resolveJsFavoriteBatchTarget(fav), isNull,
            reason: '旧 hash $type 与内置撞名，必须保持排除');
        expect(
            fav.candidateDownloadIds(),
            isNot(contains(jsId('copy_manga', 'work-7'))));
        expect(fav.candidateDownloadIds(), isNot(contains(jsId('Komiic', 'work-7'))));
      }
    });
  });

  group('resolveJsFavoriteBatchTarget 识别边界', () {
    test('包装/裸 target 同源可识别；非 JS、未知、空 target 返回 null', () async {
      await load([
        record('jstest', 'JS测试源'),
        record('other', '另一个源'),
      ]);

      final wrapped = resolveJsFavoriteBatchTarget(item(
          'js:custom_js_jstest:work-7', 'custom_js_jstest'.hashCode));
      expect(wrapped, isNotNull);
      expect(wrapped!.sourceKey, 'custom_js_jstest');
      expect(wrapped.comicId, 'work-7');

      final bare = resolveJsFavoriteBatchTarget(
          item('work-7', 'custom_js_jstest'.hashCode));
      expect(bare, isNotNull);
      expect(bare!.sourceKey, 'custom_js_jstest');
      expect(bare.comicId, 'work-7');

      // 非 JS / 未知 type / 空 target。
      expect(resolveJsFavoriteBatchTarget(
          item('work-7', FavoriteType.jm.key)), isNull);
      expect(resolveJsFavoriteBatchTarget(
          item('work-7', 'copy_manga'.hashCode)), isNull);
      expect(resolveJsFavoriteBatchTarget(item('work-7', 9999)), isNull);
      expect(resolveJsFavoriteBatchTarget(
          item('   ', 'custom_js_jstest'.hashCode)), isNull);

      // 跨源脏数据：type=jstest、包装=other → 不猜。
      expect(
          resolveJsFavoriteBatchTarget(item(
              'js:custom_js_other:work-7', 'custom_js_jstest'.hashCode)),
          isNull);
    });

    test('未装同源（裸 target）→ null；带宿主包装且 type 同哈希 → 按包装源识别', () async {
      await load([record('other', '另一个源')]);

      // 未装 jstest、无包装：反查不到 → null（回退旧路径）。
      expect(
          resolveJsFavoriteBatchTarget(
              item('work-7', 'custom_js_jstest'.hashCode)),
          isNull);

      // 带 js: 包装且 type 就是该源哈希：② 分支按包装的源识别。
      final wrappedUninstalled = resolveJsFavoriteBatchTarget(item(
          'js:custom_js_uninstalled:work-1', 'custom_js_uninstalled'.hashCode));
      expect(wrappedUninstalled, isNotNull);
      expect(wrappedUninstalled!.sourceKey, 'custom_js_uninstalled');
      expect(wrappedUninstalled.comicId, 'work-1');

      // 包装指向 other、但 type 是未装的 jstest 哈希：不猜 → null。
      expect(
          resolveJsFavoriteBatchTarget(item(
              'js:custom_js_other:work-1', 'custom_js_jstest'.hashCode)),
          isNull);
    });
  });
}
