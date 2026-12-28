/// 044 · 历史记录打开目标分发的**纯决策层**契约测试。
///
/// 背景（详见 044 计划）：
/// - 在线历史（EH/NH/JM/Picacg/Pixiv/Komiic/声明式）以前根本没有"进详情页"的
///   分支，点击必然失败；
/// - 已下载历史以前直接进阅读页，期望先进 `LocalComicDetailPage`。
///
/// 本文件只验证 `decideHistoryOpenTarget`（纯函数）与
/// `resolveHistoryOpenTarget`（生产入口，远程未配置时不得阻断在线分支）。
/// IO 层（LocalLibraryManager / DownloadManager / RemoteLibraryDataSource）的
/// 异常吞掉行为由 `resolveHistoryOpenTarget` 那条用例覆盖。
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/adapter.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/declarative/definition.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/declarative_identity.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/pages/history_open.dart';
import 'package:picakeep/pages/online_comic/declarative_comic_page.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/komiic_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/nhentai_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/picacg_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/pixiv_comic_page_v2.dart';

import 'declarative_source_workflow_test.dart' show fixture;

History _history(HistoryType type, String target) => History(
      type,
      DateTime(2026, 10, 18),
      '标题',
      '作者',
      '',
      0,
      0,
      target,
    );

HistoryOpenTarget _decide(
  HistoryType type,
  String target, {
  DownloadedItem? localItem,
}) =>
    decideHistoryOpenTarget(_history(type, target), localItem: localItem);

HistoryOpenOnline _online(
  HistoryType type,
  String target, {
  DownloadedItem? localItem,
}) {
  final result = _decide(type, target, localItem: localItem);
  expect(result, isA<HistoryOpenOnline>(),
      reason: '期望在线详情页，实际得到 $result');
  return result as HistoryOpenOnline;
}

HistoryOpenUnavailable _unavailable(
  HistoryType type,
  String target, {
  DownloadedItem? localItem,
}) {
  final result = _decide(type, target, localItem: localItem);
  expect(result, isA<HistoryOpenUnavailable>(),
      reason: '期望不可用提示，实际得到 $result');
  return result as HistoryOpenUnavailable;
}

void main() {
  late String previousComicSourceSettings;

  setUpAll(() {
    // 源注册表要应用启动时才由 `ComicSource.init()` 填充，这里手工装内置源，
    // 与 `test/history_cover_test.dart` 的既有写法一致。
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    // 本组用例验证的是「在线详情页怎么构造」，不是 R18 可见性；默认设置里
    // R18 内置源是隐藏的，会让 picacg/jm/ehentai/nhentai 走不到详情页分支。
    // 打开可见性后再断言，等价于改造前「不看可见性直接打开」的既有行为。
    previousComicSourceSettings = appdata.settings[comicSourceSettingsIndex];
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
  });

  tearDownAll(() {
    ComicSource.sources.clear();
    appdata.settings[comicSourceSettingsIndex] = previousComicSourceSettings;
  });

  group('内置在线源 → 对应详情页', () {
    test('EH 正常：完整画廊 URL → EhentaiComicPageV2(link)', () {
      const link = 'https://e-hentai.org/g/2009163/61926e092e/';
      final target = _online(HistoryType.ehentai, link);

      expect(target.sourceKey, 'ehentai');
      expect(target.page, isA<EhentaiComicPageV2>());
      expect((target.page as EhentaiComicPageV2).link, link);
    });

    test('EH 遗留 gid-token：不猜域名，给「画廊链接」不可用提示', () {
      final target = _unavailable(HistoryType.ehentai, '2009163-61926e092e');
      expect(target.reason, contains('画廊链接'));
    });

    test('NH：裸 id 与 nhentai 前缀都能解析成 NhentaiComicPageV2', () {
      for (final raw in ['605366', 'nhentai605366']) {
        final target = _online(HistoryType.nhentai, raw);
        expect(target.sourceKey, 'nhentai');
        expect(target.page, isA<NhentaiComicPageV2>());
        expect((target.page as NhentaiComicPageV2).comicId, '605366');
      }
    });

    test('JM：裸 id 与 jm 前缀都能解析成 JmComicPageV2', () {
      for (final raw in ['1472970', 'jm1472970']) {
        final target = _online(HistoryType.jmComic, raw);
        expect(target.sourceKey, 'jm');
        expect(target.page, isA<JmComicPageV2>());
        expect((target.page as JmComicPageV2).comicId, '1472970');
      }
    });

    test('JM 非法 id：给「作品标识」不可用提示', () {
      final target = _unavailable(HistoryType.jmComic, 'abc');
      expect(target.reason, contains('作品标识'));
    });

    test('Picacg：ObjectId 原样传给 PicacgComicPageV2', () {
      const id = '5f1a2b3c4d5e6f7a8b9c0d1e';
      final target = _online(HistoryType.picacg, id);
      expect(target.sourceKey, 'picacg');
      expect(target.page, isA<PicacgComicPageV2>());
      expect((target.page as PicacgComicPageV2).comicId, id);
    });

    test('Pixiv：裸 id / pixiv 前缀 / artworks 链接都归一化成数字 id', () {
      for (final raw in [
        '12345',
        'pixiv12345',
        'https://www.pixiv.net/artworks/12345',
      ]) {
        final target = _online(HistoryType.pixiv, raw);
        expect(target.sourceKey, 'pixiv');
        expect(target.page, isA<PixivComicPageV2>());
        expect((target.page as PixivComicPageV2).comicId, '12345');
      }
    });

    test('Pixiv 旧 hash type：按 source.key 归一化，不按 HistoryType.value', () {
      final target = _online(HistoryType('pixiv'.hashCode), 'pixiv12345');
      expect(target.sourceKey, 'pixiv');
      expect((target.page as PixivComicPageV2).comicId, '12345');
    });

    test('Komiic：历史侧大写 hashCode + 原始作品 id', () {
      final target = _online(HistoryType('Komiic'.hashCode), 'abcd1234');
      expect(target.sourceKey, 'komiic');
      expect(target.page, isA<KomiicComicPageV2>());
      expect((target.page as KomiicComicPageV2).comicId, 'abcd1234');
    });
  });

  group('本地优先与不可用条目', () {
    test('本地命中优先于在线分支，且不再看 type', () {
      final local = DownloadedJmComic(
        comicId: '1472970',
        name: '标题',
        downloadedChapters: const [0],
      );
      // target 是非法在线 id：若先走在线分支会得到"作品标识不可用"，
      // 能返回本地详情就证明本地优先。
      final result = _decide(HistoryType.jmComic, 'abc', localItem: local);
      expect(result, isA<HistoryOpenLocal>());
      expect((result as HistoryOpenLocal).item, same(local));
    });

    test('localAlbum 本地未命中：提示本地漫画已不在资料库', () {
      final target =
          _unavailable(HistoryType.localAlbum, 'local_album::x');
      expect(target.reason, contains('本地漫画已不在资料库'));
    });

    test('hitomi / htmanga：本仓没有内置实现 → 提示 JS 源未安装（不再硬拒）', () {
      // 改造前这里硬编码返回「本版本没有该来源，无法打开」，即使装了同站点
      // JS 源也永远打不开。现在走统一候选链：没有内置实现 → 找同站点 JS 源。
      for (final type in [HistoryType.hitomi, HistoryType.htmanga]) {
        final target = _unavailable(type, '12345');
        expect(target.reason, contains('未安装'));
        expect(target.reason, contains('JS 源'));
        expect(target.reason, isNot(contains('本版本没有该来源')));
      }
    });

    test('other：托管下载 target 找不到在线来源', () {
      final target = _unavailable(
        HistoryType.other,
        'local_download::current_download::x',
      );
      expect(target.reason, contains('未找到该漫画的在线来源'));
    });

    test('未知 type：找不到在线来源', () {
      final target =
          _unavailable(const HistoryType(987654321), 'whatever');
      expect(target.reason, contains('未找到该漫画的在线来源'));
    });

    test('空 target / 纯空白：缺少作品标识', () {
      for (final raw in ['', '   ']) {
        final target = _unavailable(HistoryType.jmComic, raw);
        expect(target.reason, contains('缺少作品标识'));
      }
    });
  });

  group('声明式源', () {
    const installationId = 'inst-1';
    const comicId = 'comic-9';
    final target = declarativeReference(installationId, comicId);
    late SourceDefinition definition;
    late DeclarativeRuntime runtime;
    late ComicSource source;
    late String previousSettings;

    setUp(() {
      previousSettings = appdata.settings[comicSourceSettingsIndex];
      definition = SourceDefinition.parse(jsonEncode(fixture()));
      runtime = DeclarativeRuntime(definition, installationId);
      // 不调用 `registerRuntimeForTesting`：它在 `App.init` 之前会访问
      // `DeclarativeSources.store`（`App.dataPath` 未初始化会抛 late 错误）。
      // 这里按它内部的等价动作手工注册，避免单元测试依赖应用启动。
      DeclarativeSources.runtimes[definition.key] = runtime;
      source = declarativeComicSource(runtime, 'test-source-data');
      ComicSource.sources.add(source);
    });

    tearDown(() {
      ComicSource.sources.removeWhere((s) => s.key == definition.key);
      DeclarativeSources.runtimes.remove(definition.key);
      runtime.transport.close();
      appdata.settings[comicSourceSettingsIndex] = previousSettings;
    });

    test('正常：runtime 的 installationId 命中 → DeclarativeComicPage', () {
      final online = _online(HistoryType('custom_json'.hashCode), target);
      expect(online.sourceKey, definition.key);
      expect(online.page, isA<DeclarativeComicPage>());
      expect((online.page as DeclarativeComicPage).comicId, comicId);
    });

    test('安装身份失效：注册表没有该 installationId → 安装已不可用', () {
      DeclarativeSources.runtimes.clear();
      final unavailable = _unavailable(
        HistoryType('custom_json'.hashCode),
        declarativeReference('inst-gone', comicId),
      );
      expect(unavailable.reason, contains('安装已不可用'));
    });

    test('源已停用：runtime 在但 ComicSource.isEnabled == false', () {
      ComicSourceSettings(enabled: {definition.key: false})
          .writeTo(appdata.settings);
      expect(ComicSource.find(definition.key)?.isEnabled, isFalse);

      final unavailable =
          _unavailable(HistoryType('custom_json'.hashCode), target);
      expect(unavailable.reason, contains('已停用'));
    });
  });

  group('生产入口 resolveHistoryOpenTarget', () {
    test('远程库未配置不阻断在线分支（异常必须按未命中吞掉）', () async {
      // 不传 localItem，走真实 IO 层：本地库未初始化 / 远程服务未配置都会抛，
      // 生产入口必须把它们当作"未命中"，仍然返回在线详情页。
      // 若把远程异常当"打开失败"，这里会变成 HistoryOpenUnavailable，
      // 大多数用户点击后仍然进不了在线详情页。
      final result = await resolveHistoryOpenTarget(
        _history(HistoryType.jmComic, '1472970'),
      );
      expect(result, isA<HistoryOpenOnline>());
      final online = result as HistoryOpenOnline;
      expect(online.sourceKey, 'jm');
      expect(online.page, isA<JmComicPageV2>());
    });
  });
}
