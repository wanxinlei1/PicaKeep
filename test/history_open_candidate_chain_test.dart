// 历史记录打开时的「源候选链 + 双向降级 + 优先度」决策层测试。
//
// ## 为什么单独一个文件
//
// `test/history_open_target_test.dart` 覆盖的是改造前的单源分发契约（详情页怎么
// 构造、id 怎么归一）。本文件覆盖**新增**的候选链行为：同站点内置↔JS 双向降级、
// R18 开关不可用、历史 hitomi/htmanga 不再硬拒、优先度对历史同样生效，以及最
// 容易串域的「历史 type=8 是 pixiv，不是收藏的 komiic」。
//
// ## 为什么用假 JS 源
//
// 历史侧的在线详情页由 `ComicSource.comicPageBuilder` 决定；假源只返回占位
// Widget，用于断言「打开的是哪一个源」。内置源用真实实例（固定 6 个），
// 页面类型断言与 `history_open_target_test.dart` 同口径。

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
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/foundation/source_open_candidates.dart';
import 'package:picakeep/pages/history_open.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/pixiv_comic_page_v2.dart';

/// 假 JS 源详情页占位：记录拿到的作品 id。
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

History _history(HistoryType type, String target) => History(
      type,
      DateTime(2026, 12, 11),
      '标题',
      '作者',
      '',
      0,
      0,
      target,
    );

/// 安装索引记录。`key` 是**源内部裸 key**（源作者写的大小写）。
JsSourceRecord _jsSourceRecord(String jsKey) => JsSourceRecord(
      key: jsKey,
      name: jsKey,
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    );

void main() {
  late Appdata savedAppdata;
  late List<ComicSource> savedSources;
  late String savedComicSourceSettings;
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
  /// `installedSourceNames` 由 `JsSources._commitIndex` 派生，直接改
  /// `JsSources.index` 不会同步它；注册表的 `sourceKeyOf` 反查读的是派生表，
  /// 所以必须走一次 `load()` 才能复现「已装源」。
  Future<void> installJsSources(List<String> jsKeys) async {
    final temp = jsTempDir ??=
        await Directory.systemTemp.createTemp('history_open_case_');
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
    savedComicSourceSettings = appdata.settings[comicSourceSettingsIndex];
    appdata =
        Appdata(); // 全新设置，避免上一个用例的启用/优先度残留
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
  });

  tearDown(() async {
    final temp = jsTempDir;
    if (temp != null) {
      jsTempDir = null;
      // 用空索引再 load 一次：`_commitIndex` 整体替换 `index` 与派生的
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
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    savedAppdata.settings[comicSourceSettingsIndex] = savedComicSourceSettings;
    appdata = savedAppdata;
  });

  group('JS 在线详情从历史重开', () {
    test('绅士漫画的本地历史标识只用于查进度，交给详情构造器的是 aid', () {
      configure();
      ComicSource.sources.add(_fakeJsSource('wnacg'));
      const target = 'js:custom_js_wnacg:412639';
      final item = _history(HistoryType('custom_js_wnacg'.hashCode), target);
      final online = decideHistoryOpenTarget(item) as HistoryOpenOnline;
      expect(online.sourceKey, 'custom_js_wnacg');
      expect((online.page as _StubPage).comicId, '412639');
      expect(item.target, target);
    });

    test('同站点切到内置源时先去包装，再走内置源的 ID 校验', () {
      configure();
      ComicSource.sources.add(_fakeJsSource('jm'));
      final item = _history(HistoryType('custom_js_jm'.hashCode),
          'js:custom_js_jm:jm1472970');
      final online = decideHistoryOpenTarget(item) as HistoryOpenOnline;
      expect(online.sourceKey, 'jm');
      expect((online.page as JmComicPageV2).comicId, '1472970');
      expect(normalizeHistoryOnlineId('jm', 'js:custom_js_jm:bad'), isNull);
    });

    test('保留站点 ID 内的冒号、URL、前导零和普通 js: 开头的标识', () {
      for (final id in ['00123', 'series:b:3', 'https://example.org:443/a:b', 'js:a:b']) {
        expect(normalizeHistoryOnlineId('custom_js_Test', id), id);
        expect(normalizeHistoryOnlineId('custom_js_Test', 'js:custom_js_Test:$id'), id);
      }
    });

    test('来源不一致、空 ID、残缺的本地包装均不能发送到站点', () {
      for (final target in ['js:custom_js_other:123', 'js:custom_js_wnacg:',
        'js:custom_js_wnacg', 'js:custom_js_:123']) {
        expect(normalizeHistoryOnlineId('custom_js_wnacg', target), isNull);
      }
    });
  });

  group('候选链：按历史域解释 type', () {
    test('历史 type=8 解释成 pixiv（**不是**收藏域的 komiic）', () {
      configure();
      final candidates = buildSourceOpenCandidates(
        domain: SourceTypeDomain.history,
        typeValue: HistoryType.pixiv.value,
        sources: ComicSource.sources,
        settings: appdata.settings,
      );

      expect(candidates, isNotEmpty);
      expect(candidates.where((c) => c.isBuiltIn), hasLength(1));
      expect(candidates.firstWhere((c) => c.isBuiltIn).sourceKey, 'pixiv');
      expect(candidates.any((c) => c.sourceKey == 'komiic'), isFalse,
          reason: '历史域 8 是 pixiv；若按收藏域解释会错误地去找 komiic');

      final target = decideHistoryOpenTarget(
        _history(HistoryType.pixiv, '11223344'),
      );
      expect(target, isA<HistoryOpenOnline>());
      expect((target as HistoryOpenOnline).sourceKey, 'pixiv');
      expect(target.page, isA<PixivComicPageV2>());
    });

    test('收藏域 type=8 才是 komiic（同一数字两侧含义不同）', () {
      configure();
      final favoriteCandidates = buildSourceOpenCandidates(
        domain: SourceTypeDomain.favorite,
        typeValue: 8, // FavoriteType.komiic.key
        sources: ComicSource.sources,
        settings: appdata.settings,
      );
      expect(favoriteCandidates.firstWhere((c) => c.isBuiltIn).sourceKey,
          'komiic',
          reason: '收藏域 8 是 komiic');
    });
  });

  group('hitomi / htmanga 不再硬拒（回归）', () {
    test('装了同站点 JS 源 → 历史条目能打开', () {
      configure();
      ComicSource.sources.add(_fakeJsSource('hitomi', name: 'HitomiJS'));

      final target =
          decideHistoryOpenTarget(_history(HistoryType.hitomi, '12345'));

      expect(target, isA<HistoryOpenOnline>());
      final online = target as HistoryOpenOnline;
      expect(online.sourceKey, 'custom_js_hitomi');
      expect(online.page, isA<_StubPage>());
      expect((online.page as _StubPage).comicId, '12345');
    });

    test('没装 JS 源 → 提示 JS 源未安装，而不是「本版本没有该来源」', () {
      configure();
      final target =
          decideHistoryOpenTarget(_history(HistoryType.hitomi, '12345'));

      expect(target, isA<HistoryOpenUnavailable>());
      final reason = (target as HistoryOpenUnavailable).reason;
      expect(reason, contains('JS 源「hitomi」未安装'));
      expect(reason, isNot(contains('本版本没有该来源')));
    });

    test('localAlbum 不生成候选：仍是「已不在资料库」', () {
      configure();
      final target = decideHistoryOpenTarget(
          _history(HistoryType.localAlbum, 'local_album::x'));
      expect(target, isA<HistoryOpenUnavailable>());
      expect((target as HistoryOpenUnavailable).reason, contains('本地漫画已不在资料库'));
    });
  });

  group('双向降级', () {
    test('内置源被 R18 隐藏 → JS 源兜底，且成功打开后仍提示 R18', () {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));

      final target =
          decideHistoryOpenTarget(_history(HistoryType.jmComic, '1472970'));

      expect(target, isA<HistoryOpenOnline>());
      final online = target as HistoryOpenOnline;
      expect(online.sourceKey, 'custom_js_jm');
      expect(online.notice, isNotNull,
          reason: '历史侧与收藏侧同规则：R18 降级成功仍要提示开关未打开');
      expect(online.notice, contains('R18'));
      expect(online.notice, contains('设置 → 浏览'));
    });

    test('JS 源已停用 / 未装（JS 优先）→ 内置源兜底', () {
      configure(
        priority: SourceOpenPriority.jsFirst,
        enabled: const <String, bool>{'custom_js_jm': false},
      );
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));

      final target =
          decideHistoryOpenTarget(_history(HistoryType.jmComic, '1472970'));

      expect(target, isA<HistoryOpenOnline>());
      final online = target as HistoryOpenOnline;
      expect(online.sourceKey, 'jm');
      expect(online.page, isA<JmComicPageV2>());
      expect(online.notice, isNull, reason: '普通降级不提示');
    });

    test('内置源手动停用 → JS 源兜底，不提示（非内容相关降级）', () {
      configure(enabled: const <String, bool>{'jm': false});
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));

      final target =
          decideHistoryOpenTarget(_history(HistoryType.jmComic, '1472970'));

      expect(target, isA<HistoryOpenOnline>());
      expect((target as HistoryOpenOnline).sourceKey, 'custom_js_jm');
      expect(target.notice, isNull);
    });

    test('R18 关闭 + JS 未装 → 合并原因并指向开关', () {
      configure(r18Visible: false);
      final target =
          decideHistoryOpenTarget(_history(HistoryType.jmComic, '1472970'));

      expect(target, isA<HistoryOpenUnavailable>());
      final reason = (target as HistoryOpenUnavailable).reason;
      expect(reason, contains('R18'));
      expect(reason, contains('设置 → 浏览'));
      expect(reason, contains('未安装'));
      expect(reason, contains('；'), reason: '全部失败必须合并所有原因');
    });
  });

  group('052「怎么去」层零改动', () {
    test('HistoryOpenOnline 带 notice 时，决策层仍只产 ShowDetail 且 notice 不串', () {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));
      final history = _history(HistoryType.jmComic, '1472970');
      final target = decideHistoryOpenTarget(history);
      expect(target, isA<HistoryOpenOnline>());

      // 三档行为与改造前一致：detailFirst → ShowDetail；ask → Ask。
      for (final mode in HistoryOpenMode.values) {
        final action = decideHistoryOpenAction(history, target, mode);
        if (mode == HistoryOpenMode.ask) {
          expect(action, isA<HistoryOpenAsk>());
        } else {
          expect(action, isA<HistoryOpenShowDetail>());
        }
      }
    });
  });

  group('大写源 key：历史导入形态哈希（回归）', () {
    test('已装 ManHuaGui：custom_ManHuaGui 哈希 → 候选可用且能打开', () async {
      // 真机症状（与收藏侧同源）：venera 导入历史的落库 type 是
      // `'custom_ManHuaGui'.hashCode`；候选链若用小写裸 key 算哈希，就与落库的
      // 原始大小写哈希永不相等 → 明明装了源却提示「JS 源未安装」。
      await installJsSources(const <String>['ManHuaGui']);
      configure();
      ComicSource.sources.add(_fakeJsSource('ManHuaGui', name: 'ManHuaGui'));

      final type = HistoryType('custom_ManHuaGui'.hashCode);
      final candidates = buildSourceOpenCandidates(
        domain: SourceTypeDomain.history,
        typeValue: type.value,
        sources: ComicSource.sources,
        settings: appdata.settings,
      );

      expect(candidates, hasLength(1));
      final candidate = candidates.single;
      expect(candidate.isBuiltIn, isFalse);
      expect(candidate.sourceKey, 'custom_js_ManHuaGui');
      expect(candidate.siteKey, 'manhuagui', reason: '站点配对仍按小写归一');
      expect(candidate.isAvailable, isTrue,
          reason: '源已装且启用，不得报不可用');
      expect(
        candidates.any((c) => (c.unavailableReason ?? '').contains('未安装')),
        isFalse,
        reason: '已装大写 key 的源不能被误报成「JS 源未安装」',
      );

      // 端到端：历史条目确实由该 JS 源打开，而不是「未找到在线来源」。
      final target = decideHistoryOpenTarget(_history(type, '12345'));
      expect(target, isA<HistoryOpenOnline>());
      final online = target as HistoryOpenOnline;
      expect(online.sourceKey, 'custom_js_ManHuaGui');
      expect(online.page, isA<_StubPage>());
      expect((online.page as _StubPage).comicId, '12345');
    });
  });

  group('裸 key 哈希：源已装时 storageTypeOf 的归一形态（回归）', () {
    test('已装 ManHuaGui：裸 key 哈希 → 候选可用且能打开', () async {
      // 与收藏侧同源（见 `favorite_open_candidate_chain_test.dart` 同名用例）：
      // 导入时源已安装，历史落库经 `storageTypeOf` 归一成 `'ManHuaGui'.hashCode`
      // （69 号计划 §13）。这条形态既不是 `custom_<key>` 也不是
      // `custom_js_<key>`，注册表的两级反查（别名表 / 已装源反查）都拿不到
      // sourceKey；候选链会走「hash 形态逐源比对」兜底，靠 `_sourceDeclaresType`
      // 的第 4 条判据（`bare.hashCode`，**保留原始大小写**）命中。
      // 删掉该判据时本用例会退化成「JS 源「ManHuaGui」未安装」。
      await installJsSources(const <String>['ManHuaGui']);
      configure();
      ComicSource.sources.add(_fakeJsSource('ManHuaGui', name: 'ManHuaGui'));

      final type = HistoryType('ManHuaGui'.hashCode);
      final candidates = buildSourceOpenCandidates(
        domain: SourceTypeDomain.history,
        typeValue: type.value,
        sources: ComicSource.sources,
        settings: appdata.settings,
      );

      expect(candidates, hasLength(1), reason: '裸 key 哈希形态也要认出来');
      final candidate = candidates.single;
      expect(candidate.isBuiltIn, isFalse);
      expect(candidate.sourceKey, 'custom_js_ManHuaGui');
      expect(candidate.siteKey, 'manhuagui', reason: '站点配对仍按小写归一');
      expect(candidate.isAvailable, isTrue,
          reason: '源已装且启用，不得报不可用');
      expect(candidate.unavailableReason, isNull);
      expect(
        candidates.any((c) => (c.unavailableReason ?? '').contains('未安装')),
        isFalse,
        reason: '已装源的裸 key 哈希形态不能被误报成「JS 源未安装」',
      );

      // 端到端：历史条目确实由该 JS 源打开，而不是「未找到在线来源」。
      final target = decideHistoryOpenTarget(_history(type, '12345'));
      expect(target, isA<HistoryOpenOnline>());
      final online = target as HistoryOpenOnline;
      expect(online.sourceKey, 'custom_js_ManHuaGui');
      expect(online.page, isA<_StubPage>());
      expect((online.page as _StubPage).comicId, '12345');
    });
  });
}
