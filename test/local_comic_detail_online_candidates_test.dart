/// 本地详情页「在线详情」走候选链（89 §14.19）。
///
/// 真机症状：venera 导入/写回的 NH 已下载条目（`CustomDownloadedItem`
/// `sourceKey='nhentai'`、`DownloadType.other`）点「在线详情」时直接开内置 NH
/// 页面，内置 NH 网络请求 403 / 站点验证页；而普通在线入口在 R18 未开时会
/// 降级到同站点 JS 源并提示。这里把「本地详情」接进与收藏 / 历史同一条候选链。
///
/// 用假 JS 源（`custom_js_<key>`）承接页面：只返回占位 Widget 并记录拿到的 id，
/// 用于断言「打开的是哪一个源、传了什么 id」。内置源用真实实例。
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/source_open_candidates.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';
import 'package:picakeep/pages/online_comic/nhentai_comic_page_v2.dart';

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

/// venera 匹配写回后的 NH 下载记录：`type=other`、`sourceKey='nhentai'`、
/// `id=venera_<sha1>`，源站 id 在 `comicId`。
CustomDownloadedItem _writebackNh({String comicId = '687575'}) =>
    CustomDownloadedItem(
      id: 'venera_0123456789abcdef',
      name: 'NH 作品',
      subTitle: '',
      tags: const <String>[],
      sourceKey: 'nhentai',
      sourceName: 'nhentai',
      cover: '',
      comicId: comicId,
      downloadedEps: const <int>[],
      chapters: null,
    );

/// managed 链路（本地库包装）的同一行。
LocalLibraryComicItem _managedWritebackNh({String comicId = '687575'}) {
  final record = _writebackNh(comicId: comicId);
  return LocalLibraryComicItem(
    itemId: 'local_download::current_download::venera_0123456789abcdef',
    originalId: 'venera_0123456789abcdef',
    type: DownloadType.other,
    name: record.name,
    subTitle: '',
    tags: const <String>[],
    sourceDisplayName: 'nhentai',
    fileSystemPath: '',
    episodeFiles: const <int, List<String>>{},
    downloadedEps: const <int>[],
    eps: const <String>['EP 1'],
    localCoverPath: null,
    localStorageExists: false,
    canDelete: false,
    aliases: const <String>[
      'venera_0123456789abcdef',
      'pk-fav-wb::nhentai::687575',
    ],
    sourceRowJson: jsonEncode(record.toJson()),
  );
}

void main() {
  late Appdata savedAppdata;
  late List<ComicSource> savedSources;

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

  setUp(() {
    savedAppdata = appdata;
    savedSources = List<ComicSource>.of(ComicSource.sources);
    appdata = Appdata();
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
  });

  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    appdata = savedAppdata;
  });

  group('buildSourceOpenCandidates · 显式站点锚点', () {
    test('anchor=nhentai：R18 隐藏时内置不可用、同站点 JS 可用（不按 typeValue 消歧）',
        () {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('nhentai'));

      final candidates = buildSourceOpenCandidates(
        domain: SourceTypeDomain.favorite,
        // 故意给一个与会话无关的 typeValue：锚点模式下它不参与解释。
        typeValue: 0,
        sources: ComicSource.sources,
        settings: appdata.settings,
        anchorSourceKey: 'nhentai',
      );

      final builtIn = candidates.firstWhere((c) => c.isBuiltIn);
      expect(builtIn.sourceKey, 'nhentai');
      expect(builtIn.r18Blocked, isTrue);
      expect(builtIn.isAvailable, isFalse);
      final js = candidates.firstWhere((c) => !c.isBuiltIn);
      expect(js.sourceKey, 'custom_js_nhentai');
      expect(js.siteKey, 'nhentai');
      expect(js.isAvailable, isTrue);
    });

    test('anchor=Komiic（大写）按小写站点配对到内置 komiic', () {
      configure();
      final candidates = buildSourceOpenCandidates(
        domain: SourceTypeDomain.favorite,
        typeValue: 0,
        sources: ComicSource.sources,
        settings: appdata.settings,
        anchorSourceKey: 'Komiic',
      );

      expect(candidates, isNotEmpty);
      final builtIn = candidates.firstWhere((c) => c.isBuiltIn);
      expect(builtIn.sourceKey, 'komiic');
      expect(builtIn.siteKey, 'komiic');
    });

    test('不为无关站点生成候选', () {
      configure();
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));
      final candidates = buildSourceOpenCandidates(
        domain: SourceTypeDomain.favorite,
        typeValue: 0,
        sources: ComicSource.sources,
        settings: appdata.settings,
        anchorSourceKey: 'nhentai',
      );

      expect(
        candidates.any((c) => c.sourceKey == 'custom_js_jm'),
        isFalse,
        reason: '锚点是 nhentai，同站点之外的 JS 源不能被带进来',
      );
    });

    test('空锚点字符串等价于未传（旧调用方不受影响）', () {
      configure();
      List<String> keys(String? anchor) => buildSourceOpenCandidates(
            domain: SourceTypeDomain.favorite,
            typeValue: 8, // 收藏域 8 = komiic
            sources: ComicSource.sources,
            settings: appdata.settings,
            anchorSourceKey: anchor,
          ).map((c) => c.sourceKey).toList();

      expect(keys(''), keys(null));
    });
  });

  group('resolveLocalDetailOnlineOpen · 内置不可用降级到 JS 源', () {
    test('venera 写回 NH + R18 隐藏 + JS 可用 → 选 JS 源、带 R18 提示、id 用 comicId',
        () {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));

      final result = resolveLocalDetailOnlineOpen(_writebackNh());

      expect(result.canOpen, isTrue);
      expect(result.sourceKey, 'custom_js_nhentai');
      expect(result.page, isA<_StubPage>());
      expect((result.page as _StubPage).comicId, '687575');
      final notice = result.notice;
      expect(notice, isNotNull);
      expect(notice, contains('R18'));
      expect(notice, contains('内置源「Nhentai」不可用'));
      expect(notice, contains('已改用 JS 源「nhentai」打开'));
      expect(notice, contains('设置 → 浏览'));
    });

    test('managed 链路（LocalLibraryComicItem 包装）走同一候选链', () {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));

      final result = resolveLocalDetailOnlineOpen(_managedWritebackNh());

      expect(result.sourceKey, 'custom_js_nhentai');
      expect((result.page as _StubPage).comicId, '687575');
      expect(result.notice, contains('R18'));
    });

    test('内置 NH 下载（DownloadType.nhentai）也按站点锚点降级到 JS', () {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));

      final result = resolveLocalDetailOnlineOpen(
        NhentaiDownloadedComic(comicID: '123456', title: 'NH'),
      );

      expect(result.sourceKey, 'custom_js_nhentai');
      expect((result.page as _StubPage).comicId, '123456');
      expect(result.notice, contains('R18'));
    });

    test('内置 NH 可用（R18 可见）时优先内置，不提示', () {
      configure(r18Visible: true);
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));

      final result = resolveLocalDetailOnlineOpen(_writebackNh());

      expect(result.sourceKey, 'nhentai');
      expect(result.page, isA<NhentaiComicPageV2>());
      expect((result.page as NhentaiComicPageV2).comicId, '687575');
      expect(result.notice, isNull, reason: '普通打开不需要提示');
    });

    test('JS 优先设置下即使内置可用也先选 JS', () {
      configure(priority: SourceOpenPriority.jsFirst);
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));

      final result = resolveLocalDetailOnlineOpen(_writebackNh());

      expect(result.sourceKey, 'custom_js_nhentai');
      expect(result.notice, isNull);
    });

    test('内置手动停用 → JS 兜底，不提示（非内容相关降级）', () {
      configure(enabled: const <String, bool>{'nhentai': false});
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));

      final result = resolveLocalDetailOnlineOpen(_writebackNh());

      expect(result.sourceKey, 'custom_js_nhentai');
      expect(result.notice, isNull);
    });

    test('R18 隐藏 + JS 未装 → 合并原因并指向开关', () {
      configure(r18Visible: false);

      final result = resolveLocalDetailOnlineOpen(_writebackNh());

      expect(result.canOpen, isFalse);
      final reason = result.unavailableReason!;
      expect(reason, contains('R18'));
      expect(reason, contains('设置 → 浏览'));
      expect(reason, contains('未安装'));
      expect(reason, contains('；'), reason: '全部失败必须合并所有原因');
    });

    test('R18 隐藏 + JS 源已停用 → 合并原因含「已停用」', () {
      configure(
        r18Visible: false,
        enabled: const <String, bool>{'custom_js_nhentai': false},
      );
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));

      final result = resolveLocalDetailOnlineOpen(_writebackNh());

      expect(result.canOpen, isFalse);
      expect(result.unavailableReason, contains('已停用'));
      expect(result.unavailableReason, contains('；'));
    });

    test('EH：内置不可用时 JS 源拿到完整画廊链接（不是 gid-token）', () {
      const link = 'https://e-hentai.org/g/220980/abc123def/';
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('ehentai', name: 'ehentai.js'));
      final item = LocalLibraryComicItem(
        itemId: 'local_download::current_download::220980-abc123def',
        originalId: '220980-abc123def',
        type: DownloadType.ehentai,
        name: 'EH',
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: 'E-Hentai',
        fileSystemPath: '',
        episodeFiles: const <int, List<String>>{},
        downloadedEps: const <int>[0],
        eps: const <String>['EP 1'],
        localCoverPath: null,
        localStorageExists: false,
        canDelete: false,
        aliases: const <String>[],
        sourceRowJson: jsonEncode(
          DownloadedGallery(galleryTitle: 'EH', link: link).toJson(),
        ),
      );

      final result = resolveLocalDetailOnlineOpen(item);

      expect(result.sourceKey, 'custom_js_ehentai');
      expect((result.page as _StubPage).comicId, link);
      expect(result.notice, contains('R18'));
    });

    test('JM：降级到 JS 源时传纯数字 id（剥 jm 前缀）', () {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('jm', name: 'jm.js'));

      final result = resolveLocalDetailOnlineOpen(
        DownloadedJmComic(
          comicId: '1472970',
          name: 'JM',
          downloadedChapters: const <int>[0],
        ),
      );

      expect(result.sourceKey, 'custom_js_jm');
      expect((result.page as _StubPage).comicId, '1472970');
    });

    test('无站点信息（other + 无 sourceKey）→ 不可打开且给可读原因', () {
      configure();
      final item = CustomDownloadedItem(
        id: 'x',
        name: 'x',
        subTitle: '',
        tags: const <String>[],
        sourceKey: '',
        sourceName: '',
        cover: '',
        comicId: '',
        downloadedEps: const <int>[],
        chapters: null,
      );

      final result = resolveLocalDetailOnlineOpen(item);

      expect(result.canOpen, isFalse);
      expect(result.unavailableReason, contains('在线ID'));
    });
  });

  group('supportsVisitOnline · 入口不因当前 R18 / 停用而消失', () {
    test('venera 写回 NH：R18 隐藏 + JS 未装也保留入口（点击给原因）', () {
      configure(r18Visible: false);
      expect(supportsVisitOnline(_writebackNh()), isTrue);
    });

    test('venera 写回 NH：R18 隐藏 + JS 可用入口可见', () {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));
      expect(supportsVisitOnline(_writebackNh()), isTrue);
    });

    test('未注册的同站点（拷贝漫画）无候选 → 入口隐藏', () {
      configure();
      final item = CustomDownloadedItem(
        id: 'copy123',
        name: '拷贝',
        subTitle: '',
        tags: const <String>[],
        sourceKey: 'copy_manga',
        sourceName: '拷贝漫画',
        cover: '',
        comicId: '123',
        downloadedEps: const <int>[],
        chapters: null,
      );
      expect(supportsVisitOnline(item), isFalse);
    });

    test('无站点信息条目（other + 空 sourceKey）→ 入口隐藏', () {
      configure();
      final item = CustomDownloadedItem(
        id: 'x',
        name: 'x',
        subTitle: '',
        tags: const <String>[],
        sourceKey: '',
        sourceName: '',
        cover: '',
        comicId: '',
        downloadedEps: const <int>[],
        chapters: null,
      );
      expect(supportsVisitOnline(item), isFalse);
    });
  });
}
