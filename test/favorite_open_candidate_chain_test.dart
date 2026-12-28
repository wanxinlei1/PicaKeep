// 收藏条目打开时的「源候选链 + 双向降级 + 优先度」决策层单测。
//
// ## 为什么不碰真实 IO
//
// `resolveOpenTarget` 第一步会查本地下载（本地库 / 下载库都是真实文件与 sqlite）。
// 本文件用 `OpenFavoriteComicHelper.debugResolveDownloadedItemOverride` 接缝把它
// 换成纯内存结果：绝大多数用例返回 null（本地未命中），只有「本地优先」用例返回
// 一个构造出来的 [CustomDownloadedItem]。这样既覆盖了决策链，又不需要建临时目录。
//
// ## 内置源用真实实例、JS 源用假源
//
// 内置侧解析依赖 [ComicSource.builtIn] 的 6 个真实实例（picacg / ehentai / jm /
// nhentai / pixiv / komiic）与它们的详情页类型，所以用例里不伪造；JS 源只需要
// 「注册了、启用状态、有 comicPageBuilder」三件事，用 [ComicSource.named] 造假源
// 即可（页面构造器返回带 id 的占位 Widget，用于断言打开的是哪一个）。
//
// 覆盖：候选链构造（只有内置 / 只有 JS / 两者都有 × 两种优先度）、双向降级
// （JS 未装 → 内置兜底；内置 R18 关 / 停用 → JS 兜底）、全失败合并文案、
// R18 降级成功后仍提示、本地优先不被破坏、Pixiv 路径不变、声明式身份校验保留、
// Komiic 大小写归一，以及「没有候选 → 退回改造前文案」的优雅退化。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/source_open_candidates.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/komiic_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/pixiv_comic_page_v2.dart';

/// JS 源详情页占位：只记录构造时拿到的作品 id，用于断言打开的是哪个源。
class _StubPage extends StatelessWidget {
  const _StubPage(this.comicId);
  final String comicId;

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

ComicSource _fakeJsSource(String jsKey, {String? name}) => ComicSource.named(
      key: jsSourceKeyPrefix + jsKey,
      name: name ?? jsKey,
      requiresLogin: false,
      comicPageBuilder: (comic) => _StubPage(comic.id),
    );

ComicSource _fakeDeclarativeSource(String key) => ComicSource.named(
      key: key,
      name: '自定源',
      requiresLogin: false,
      comicPageBuilder: (comic) => _StubPage(comic.id),
    );

/// 安装索引记录。`key` 是**源内部裸 key**（源作者写的大小写），
/// 与 `ComicSource.key` 的 `custom_js_<key>` 是两回事。
JsSourceRecord _jsSourceRecord(String jsKey) => JsSourceRecord(
      key: jsKey,
      name: jsKey,
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    );

FavoriteItem _favorite({
  FavoriteType? type,
  String target = '123456',
  String name = '测试作品',
}) =>
    FavoriteItem(
      target: target,
      name: name,
      coverPath: '',
      author: '',
      type: type ?? FavoriteType.jm,
      tags: const <String>[],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Appdata savedAppdata;
  late List<ComicSource> savedSources;
  Directory? jsTempDir;

  /// 写来源侧设置：R18 可见性 + 各源启用状态 + 打开优先度。
  void configure({
    bool r18Visible = true,
    Map<String, bool> enabled = const <String, bool>{},
    SourceOpenPriority priority = SourceOpenPriority.builtInFirst,
  }) {
    appdata.settings[comicSourceSettingsIndex] = ComicSourceSettings(
      enabled: Map<String, bool>.of(enabled),
      r18SourcesVisible: r18Visible,
    ).encode();
    appdata.settings[sourceOpenPrioritySettingIndex] = priority.storageValue;
  }

  /// 用**真实安装索引**装载 JS 源，让 `JsSources.installedSourceNames` 生效。
  ///
  /// 为什么不直接改 `JsSources.index`：`installedSourceNames` 是由
  /// `JsSources._commitIndex` 派生的，直接赋值不会同步它；而注册表的
  /// `sourceKeyOf` 反查恰好读的是派生表。走一次 `load()` 才能复现「已装源」。
  Future<void> installJsSources(List<String> jsKeys) async {
    final temp =
        jsTempDir ??= await Directory.systemTemp.createTemp('fav_open_case_');
    final dir = Directory(p.join(temp.path, 'js_sources'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'installations.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'version': 1,
        'sources': <String, Object?>{
          for (final jsKey in jsKeys) jsKey: _jsSourceRecord(jsKey).toJson(),
        },
      }),
    );
    await JsSources.load(dataPath: temp, initJs: '// 测试用 init.js');
    ComicSourceTypeRegistry.invalidateCaches();
  }

  setUp(() {
    savedAppdata = appdata;
    savedSources = List<ComicSource>.of(ComicSource.sources);
    appdata = Appdata();
    ComicSource.sources.clear();
    // 默认本地未命中；需要「本地优先」的用例自己覆盖。
    OpenFavoriteComicHelper.debugResolveDownloadedItemOverride =
        (FavoriteItem comic) async => null;
  });

  tearDown(() async {
    final temp = jsTempDir;
    if (temp != null) {
      jsTempDir = null;
      // 用空索引再 load 一次：`_commitIndex` 会整体替换 `index` 与派生的
      // `installedSourceNames`，不把「已装源」泄漏给后续用例。
      final dir = Directory(p.join(temp.path, 'js_sources'));
      await dir.create(recursive: true);
      await File(p.join(dir.path, 'installations.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'version': 1,
          'sources': <String, Object?>{},
        }),
      );
      await JsSources.load(dataPath: temp, initJs: '// 测试用 init.js');
      ComicSourceTypeRegistry.invalidateCaches();
      JsSources.resetStoreForTesting();
      try {
        await temp.delete(recursive: true);
      } catch (_) {
        // Windows 上偶发文件占用；临时目录残留不影响结论。
      }
    }
    OpenFavoriteComicHelper.debugResolveDownloadedItemOverride = null;
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    appdata = savedAppdata;
  });

  group('候选链构造', () {
    test('只有内置：jm 收藏 → 内置候选可用 + 「JS 源未安装」说明', () {
      configure();
      final candidates = OpenFavoriteComicHelper.buildOpenCandidates(_favorite());

      expect(candidates, hasLength(2));
      expect(candidates.first.isBuiltIn, isTrue);
      expect(candidates.first.siteKey, 'jm');
      expect(candidates.first.sourceKey, 'jm');
      expect(candidates.first.isAvailable, isTrue);
      // 第二条只是「全失败时解释还有 JS 源这条路」的说明候选，不可尝试。
      expect(candidates.last.isAvailable, isFalse);
      expect(candidates.last.unavailableReason, contains('未安装'));
    });

    test('只有 JS：copyManga（枚举 7）没有内置实现 → 只由 JS 源打开', () async {
      // 内置侧只有 6 个真实实现（见 lib/comic_source/built_in/），
      // hitomi / htManga / copyManga 只是遗留 type 枚举，不能生成内置候选。
      configure();
      ComicSource.sources.add(_fakeJsSource('copy_manga', name: '拷贝漫画JS'));

      final comic = _favorite(type: FavoriteType.copyManga, target: 'comic/abc');
      final candidates = OpenFavoriteComicHelper.buildOpenCandidates(comic);

      expect(candidates, hasLength(1));
      expect(candidates.single.isBuiltIn, isFalse);
      expect(candidates.single.kind, FavoriteOpenCandidateKind.js);
      expect(candidates.single.siteKey, 'copy_manga');
      expect(candidates.single.isAvailable, isTrue);

      // `sourceKeyOf(favorite, 7)` 返回 `copy_manga`，与 JS 源
      // `custom_js_copy_manga` 归一后完全相等 → 能真正打开。
      final target = await OpenFavoriteComicHelper.resolveOpenTarget(comic);
      expect(target, isA<FavoriteOpenOnline>());
      final page = (target as FavoriteOpenOnline).page;
      expect(page, isA<_StubPage>());
      expect((page as _StubPage).comicId, 'comic/abc');
      expect(target.notice, isNull);
    });

    test('只有 JS：hitomi（枚举 3）没有内置实现 → JS 源命中', () {
      configure();
      ComicSource.sources.add(_fakeJsSource('hitomi', name: 'HitomiJS'));
      final candidates = OpenFavoriteComicHelper.buildOpenCandidates(
          _favorite(type: FavoriteType.hitomi, target: '12345'));

      expect(candidates.single.isBuiltIn, isFalse);
      expect(candidates.single.siteKey, 'hitomi');
      expect(candidates.single.isAvailable, isTrue);
    });

    test('两者都有：默认内置优先；JS 优先时顺序反转', () {
      configure();
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));
      final comic = _favorite();

      final builtInFirst = OpenFavoriteComicHelper.buildOpenCandidates(comic);
      expect(builtInFirst.first.isBuiltIn, isTrue);
      expect(builtInFirst.where((c) => !c.isBuiltIn).length, 1);
      expect(builtInFirst[1].kind, FavoriteOpenCandidateKind.js);

      configure(priority: SourceOpenPriority.jsFirst);
      final jsFirst = OpenFavoriteComicHelper.buildOpenCandidates(comic);
      expect(jsFirst.first.isBuiltIn, isFalse);
      expect(jsFirst.first.kind, FavoriteOpenCandidateKind.js);
      expect(jsFirst.last.isBuiltIn, isTrue);
    });

    test('站点归一：Komiic / komiic / custom_js_Komiic 视为同一站点', () {
      // 枚举 8 的内置 key 是 `komiic`（小写），历史别名 `sourceKeyOf(8)` 是
      // `Komiic`（大写 K）；JS 安装 key 由源作者决定大小写。三者必须都能匹配。
      for (final jsKey in const <String>['komiic', 'Komiic']) {
        ComicSource.sources.clear();
        configure(
          enabled: const <String, bool>{'komiic': false},
          priority: SourceOpenPriority.jsFirst,
        );
        ComicSource.sources.add(_fakeJsSource(jsKey, name: 'KomiicJS'));

        final candidates = OpenFavoriteComicHelper.buildOpenCandidates(
            _favorite(type: FavoriteType.komiic, target: '987654'));

        expect(candidates.first.isBuiltIn, isFalse,
            reason: 'JS 优先时 JS 候选在前（jsKey=$jsKey）');
        expect(candidates.first.siteKey, 'komiic',
            reason: 'JS key $jsKey 必须归一成站点 komiic');
        expect(candidates.first.isAvailable, isTrue);
        expect(candidates.any((c) => c.isBuiltIn && c.siteKey == 'komiic'), isTrue,
            reason: '内置 komiic 候选必须与 JS 候选同站点');
      }
    });

    test('未知 type（没有站点信息）→ 无候选（优雅退化）', () {
      configure();
      final candidates = OpenFavoriteComicHelper.buildOpenCandidates(
          _favorite(type: const FavoriteType(987654321), target: 'x'));
      expect(candidates, isEmpty);
    });
  });

  group('双向降级', () {
    test('JS 源未安装 → 内置源兜底（优先度 JS 优先也成立）', () async {
      configure(priority: SourceOpenPriority.jsFirst);
      final target = await OpenFavoriteComicHelper.resolveOpenTarget(_favorite());

      expect(target, isA<FavoriteOpenOnline>());
      final page = (target as FavoriteOpenOnline).page;
      expect(page, isA<JmComicPageV2>());
      expect((page as JmComicPageV2).comicId, '123456');
      // 普通降级不提示（用户不关心后台选了哪个源）。
      expect(target.notice, isNull);
    });

    test('内置源被 R18 开关隐藏 → JS 源兜底，且成功打开后仍提示 R18', () async {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));

      final target = await OpenFavoriteComicHelper.resolveOpenTarget(_favorite());

      expect(target, isA<FavoriteOpenOnline>());
      final online = target as FavoriteOpenOnline;
      expect(online.page, isA<_StubPage>());
      expect((online.page as _StubPage).comicId, '123456');
      expect(online.notice, isNotNull,
          reason: 'R18 开关未打开时降级到 JS 源成功，仍要提示开关未打开');
      expect(online.notice, contains('R18'));
      expect(online.notice, contains('JS 源'));
      expect(online.notice, contains('设置 → 浏览'),
          reason: '提示必须能让用户找到开关位置');
    });

    test('内置源手动停用 → JS 源兜底，不额外提示（不是内容相关降级）', () async {
      configure(enabled: const <String, bool>{'jm': false});
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));

      final target = await OpenFavoriteComicHelper.resolveOpenTarget(_favorite());

      expect(target, isA<FavoriteOpenOnline>());
      final online = target as FavoriteOpenOnline;
      expect(online.page, isA<_StubPage>());
      expect(online.notice, isNull);
    });

    test('JS 源已停用 → 内置源兜底（JS 优先时也成立）', () async {
      configure(
        priority: SourceOpenPriority.jsFirst,
        enabled: const <String, bool>{'custom_js_jm': false},
      );
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));

      final target = await OpenFavoriteComicHelper.resolveOpenTarget(_favorite());

      expect(target, isA<FavoriteOpenOnline>());
      expect((target as FavoriteOpenOnline).page, isA<JmComicPageV2>());
      expect(target.notice, isNull);
    });

    test('R18 关闭 + JS 未安装 → 合并原因，R18 文案指向开关', () async {
      configure(r18Visible: false);
      final target = await OpenFavoriteComicHelper.resolveOpenTarget(_favorite());

      expect(target, isA<FavoriteOpenUnavailable>());
      final reason = (target as FavoriteOpenUnavailable).reason;
      expect(reason, contains('R18'));
      expect(reason, contains('未安装'), reason: '必须同时说明 JS 源未安装');
      expect(reason, contains('；'), reason: '全部失败时必须合并原因，不能只显示一条');
      expect(reason, contains('设置 → 浏览'), reason: 'R18 提示必须指向开关位置');
    });

    test('全失败：内置停用 + JS 停用 → 两条原因都出现', () async {
      configure(
        enabled: const <String, bool>{
          'jm': false,
          'custom_js_jm': false,
        },
      );
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));
      final target = await OpenFavoriteComicHelper.resolveOpenTarget(_favorite());

      expect(target, isA<FavoriteOpenUnavailable>());
      final reason = (target as FavoriteOpenUnavailable).reason;
      expect(reason, contains('内置源「禁漫」已停用'));
      expect(reason, contains('JS 源「jm.js」已停用'));
      expect(reason, contains('；'));
    });

    test('hitomi 无内置实现 + JS 未安装 → 只提示 JS 未安装', () async {
      configure();
      final target = await OpenFavoriteComicHelper.resolveOpenTarget(
          _favorite(type: FavoriteType.hitomi, target: '12345'));

      expect(target, isA<FavoriteOpenUnavailable>());
      final reason = (target as FavoriteOpenUnavailable).reason;
      expect(reason, contains('JS 源「hitomi」未安装'));
      expect(reason, isNot(contains('内置源')),
          reason: 'hitomi 没有内置实现，不该虚构内置源原因');
    });

    test('JS 源已卸载但历史别名可反查 → 降级内置源（Komiic hash type）', () async {
      // 落库 type 是 `'Komiic'.hashCode`（不是枚举 8）。注册表 legacy 别名表能
      // 反查出 `Komiic`，归一后与内置 komiic 同站点 → 即使 JS 源已卸载，也能
      // 由内置源兜底。这是「源没装 → 内置源兜底」在现有反查能力下的最短路径。
      configure();
      final comic = FavoriteItem(
        target: '987654',
        name: 'Komiic 作品',
        coverPath: '',
        author: '',
        type: FavoriteType('Komiic'.hashCode),
        tags: const <String>[],
      );

      final candidates = OpenFavoriteComicHelper.buildOpenCandidates(comic);
      expect(candidates.first.isBuiltIn, isTrue);
      expect(candidates.first.siteKey, 'komiic');

      final target = await OpenFavoriteComicHelper.resolveOpenTarget(comic);
      expect(target, isA<FavoriteOpenOnline>());
      expect((target as FavoriteOpenOnline).page, isA<KomiicComicPageV2>());
      expect(target.notice, isNull);
    });

    test('没有候选（未知 type）→ 退回改造前文案', () async {
      configure();
      final target = await OpenFavoriteComicHelper.resolveOpenTarget(
          _favorite(type: const FavoriteType(987654321), target: 'x'));

      expect(target, isA<FavoriteOpenUnavailable>());
      expect((target as FavoriteOpenUnavailable).reason,
          '该条目没有本地下载，且其来源暂不支持在线打开');
    });
  });

  group('既有行为零变化', () {
    test('本地下载优先：本地命中时 R18 与 JS 源都不参与', () async {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));
      final localItem = CustomDownloadedItem(
        id: 'jm123456',
        name: '本地版本',
        subTitle: '',
        tags: const <String>[],
        downloadedEps: const <int>[1],
        sourceKey: 'jm',
        sourceName: '禁漫',
        cover: '',
        comicId: '123456',
      );
      OpenFavoriteComicHelper.debugResolveDownloadedItemOverride =
          (FavoriteItem comic) async => localItem;

      final target = await OpenFavoriteComicHelper.resolveOpenTarget(_favorite());

      expect(target, isA<FavoriteOpenLocal>());
      expect((target as FavoriteOpenLocal).item, same(localItem));
    });

    test('Pixiv 走既有内置详情页，无候选链副作用', () async {
      configure();
      final target = await OpenFavoriteComicHelper.resolveOpenTarget(
          _favorite(type: FavoriteType.pixiv, target: '1234567'));

      expect(target, isA<FavoriteOpenOnline>());
      final online = target as FavoriteOpenOnline;
      expect(online.page, isA<PixivComicPageV2>());
      expect(online.notice, isNull);
    });

    test('声明式身份校验保留：installationId 对不上时给原文案', () async {
      configure();
      // 声明式源收藏的 type 是 `'custom_<key>'.hashCode`（见
      // declarative_comic_page.dart 的 `_favorite`）。注册表的两级反查看不到
      // 声明式源，候选链会退回「hash 形态逐源比对」兜底。
      ComicSource.sources.add(_fakeDeclarativeSource('custom_copy_manga'));
      final comic = FavoriteItem(
        target: 'declarative:not-installed:comic-1',
        name: '测试作品',
        coverPath: '',
        author: '',
        type: FavoriteType('custom_copy_manga'.hashCode),
        tags: const <String>[],
      );

      final target = await OpenFavoriteComicHelper.resolveOpenTarget(comic);

      expect(target, isA<FavoriteOpenUnavailable>());
      expect((target as FavoriteOpenUnavailable).reason,
          '原安装身份已不可用；同名新安装不能接管此收藏');
    });

    test('声明式源停用 → 保留原文案', () async {
      configure(enabled: const <String, bool>{'custom_copy_manga': false});
      ComicSource.sources.add(_fakeDeclarativeSource('custom_copy_manga'));
      final comic = FavoriteItem(
        target: 'declarative:installation:comic-1',
        name: '测试作品',
        coverPath: '',
        author: '',
        type: FavoriteType('custom_copy_manga'.hashCode),
        tags: const <String>[],
      );

      final target = await OpenFavoriteComicHelper.resolveOpenTarget(comic);

      expect(target, isA<FavoriteOpenUnavailable>());
      expect((target as FavoriteOpenUnavailable).reason,
          '收藏所属源已停用；本地资料仍可使用');
    });
  });

  group('优先度设置本身', () {
    test("默认档 = 内置源优先；存储值 '0' / '1' 稳定", () {
      expect(sourceOpenPrioritySettingIndex, 138);
      expect(sourceOpenPriorityFromSettings(Appdata.defaultSettingsValues),
          SourceOpenPriority.builtInFirst);
      expect(SourceOpenPriority.builtInFirst.storageValue, '0');
      expect(SourceOpenPriority.jsFirst.storageValue, '1');
      expect(SourceOpenPriority.fromStorage(''), SourceOpenPriority.builtInFirst);
      expect(SourceOpenPriority.fromStorage('garbage'),
          SourceOpenPriority.builtInFirst);
      expect(sourceOpenPriorityFromSettings(const <String>[]),
          SourceOpenPriority.builtInFirst);
    });
  });

  group('大写源 key：哈希判据必须保留原始大小写（回归）', () {
    test('已装 ManHuaGui：venera 导入形态 custom_ManHuaGui 哈希 → 候选可用且能打开',
        () async {
      // 真机症状：注册表能反查出源（`oldGate=true`），但候选链用小写裸 key 算哈希
      // → `'custom_manhuagui'.hashCode` ≠ 落库的 `'custom_ManHuaGui'.hashCode`
      // → 明明装了源却提示「JS 源未安装」，收藏打不开。
      await installJsSources(const <String>['ManHuaGui']);
      configure();
      ComicSource.sources.add(_fakeJsSource('ManHuaGui', name: 'ManHuaGui'));

      final comic = _favorite(
        type: FavoriteType('custom_ManHuaGui'.hashCode),
        target: '12345',
      );
      final candidates = OpenFavoriteComicHelper.buildOpenCandidates(comic);

      expect(candidates, hasLength(1));
      final candidate = candidates.single;
      expect(candidate.isBuiltIn, isFalse);
      expect(candidate.siteKey, 'manhuagui', reason: '站点配对仍按小写归一');
      expect(candidate.sourceKey, 'custom_js_ManHuaGui');
      expect(candidate.isAvailable, isTrue,
          reason: '源已装且启用，不得报不可用');
      expect(candidate.unavailableReason, isNull);
      expect(
        candidates.any((c) => (c.unavailableReason ?? '').contains('未安装')),
        isFalse,
        reason: '已装大写 key 的源不能被误报成「JS 源未安装」',
      );

      // 端到端：确实由该 JS 源打开，而不是退回改造前文案。
      final target = await OpenFavoriteComicHelper.resolveOpenTarget(comic);
      expect(target, isA<FavoriteOpenOnline>());
      final page = (target as FavoriteOpenOnline).page;
      expect(page, isA<_StubPage>());
      expect((page as _StubPage).comicId, '12345');
    });

    test('已装 ManHuaGui：运行期形态 custom_js_ManHuaGui 哈希 → 候选可用',
        () async {
      // 守卫：`source.key.hashCode` 这条本来就能命中，三形态判据改动后必须原样成立。
      await installJsSources(const <String>['ManHuaGui']);
      configure();
      ComicSource.sources.add(_fakeJsSource('ManHuaGui', name: 'ManHuaGui'));

      final comic = _favorite(
        type: FavoriteType('custom_js_ManHuaGui'.hashCode),
        target: '12345',
      );
      final candidates = OpenFavoriteComicHelper.buildOpenCandidates(comic);
      expect(candidates, hasLength(1));
      expect(candidates.single.isAvailable, isTrue);
      expect(candidates.single.sourceKey, 'custom_js_ManHuaGui');
    });

    test('已装 ManHuaGui：裸 key 哈希（storageTypeOf 归一后的 venera 存储形态）→ 候选可用',
        () async {
      // 导入时源已安装：收藏落库经 `storageTypeOf` 归一成 `'ManHuaGui'.hashCode`
      // （见 69 号计划「修时同时补 `_sourceDeclaresType` 的裸 key 形态」）。
      await installJsSources(const <String>['ManHuaGui']);
      configure();
      ComicSource.sources.add(_fakeJsSource('ManHuaGui', name: 'ManHuaGui'));

      final comic = _favorite(
        type: FavoriteType('ManHuaGui'.hashCode),
        target: '12345',
      );
      final candidates = OpenFavoriteComicHelper.buildOpenCandidates(comic);
      expect(candidates, hasLength(1), reason: '裸 key 哈希形态也要认出来');
      expect(candidates.single.isAvailable, isTrue);
      expect(candidates.single.sourceKey, 'custom_js_ManHuaGui');
    });

    test('Komiic / komiic 交叉：各自匹配自己的 type，站点等价仍按小写', () async {
      await installJsSources(const <String>['Komiic', 'komiic']);
      configure();
      ComicSource.sources
        ..add(_fakeJsSource('Komiic', name: 'Komiic 大写'))
        ..add(_fakeJsSource('komiic', name: 'komiic 小写'));

      // 站点配对仍要大小写归一：两个源都是 komiic 站点。
      expect(siteKeyOfSourceKey('custom_js_Komiic'), 'komiic');
      expect(siteKeyOfSourceKey('custom_js_komiic'), 'komiic');

      for (final jsKey in const <String>['Komiic', 'komiic']) {
        final candidates = OpenFavoriteComicHelper.buildOpenCandidates(
          _favorite(type: FavoriteType('custom_$jsKey'.hashCode), target: '1'),
        );
        final custom = candidates.where((c) => !c.isBuiltIn).toList();
        expect(custom, hasLength(1),
            reason: '$jsKey 的导入形态 type 只能匹配它自己，不能匹配同站点另一个源');
        expect(custom.single.sourceKey, 'custom_js_$jsKey');
        expect(custom.single.isAvailable, isTrue);
        expect(custom.single.siteKey, 'komiic');
      }
    });
  });
}
