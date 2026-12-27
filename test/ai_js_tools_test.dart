/// 127 号计划：AI 工具接入 JS 自定源 —— 搜索 / 详情 / 下载（阶段 B、C 的最小验收）。
///
/// - `SearchOnlineTool`：JS 源走 `SearchPageData.openSession`（sourceKey 原样、
///   `jsOptions` 留空 = 源默认），返回 `{source,page,maxPage?,items}`；schema enum
///   动态含 active JS 源（无 allowedSources 限制时模型也能看到）。
/// - `GetComicDetailTool`：JS 源过源校验 / id 归一（`js:custom_js_<key>:<id>` 包装
///   剥回裸 id、串源包装拒绝）、走统一入口、返回 JS 详情 JSON。
/// - `DownloadComicTool`：未激活 JS 源仍 `unsupported source`；schema 含 active JS 源。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/ai/ai_comic_detail_json.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/ai_tool.dart';
import 'package:picakeep/foundation/ai/tools/download_comic_tool.dart';
import 'package:picakeep/foundation/ai/tools/get_comic_detail_tool.dart';
import 'package:picakeep/foundation/ai/tools/search_online_tool.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _jsKey = 'custom_js_wnacg';

class _FakeComic extends BaseComic {
  const _FakeComic({
    required this.id,
    required this.title,
    this.subTitle = '',
    this.cover = '',
    this.tags = const <String>[],
  });

  @override
  final String id;
  @override
  final String title;
  @override
  final String subTitle;
  @override
  final String cover;
  @override
  final List<String> tags;
  @override
  String get description => '';
  @override
  Map<String, dynamic> toJson() => {'kind': 'fake', 'id': id};
}

final _t0 = DateTime(2026, 12, 27, 15, 0, 0);

/// 注册一个 JS 源（key = [sourceKey]，带 searchPageData 记录收到的 keyword/page）。
ComicSource _registerJsSource(
  List<({String keyword, int page, String option})> calls, {
  String sourceKey = _jsKey,
  String name = '绅士漫画',
  bool requiresLogin = false,
}) {
  final source = ComicSource.named(
    key: sourceKey,
    name: name,
    data: <String, dynamic>{},
    requiresLogin: requiresLogin,
    searchPageData: SearchPageData(
      loadPage: (keyword, page, option) async {
        calls.add((keyword: keyword, page: page, option: option));
        return const Res<List<BaseComic>>(
          <BaseComic>[
            _FakeComic(
              id: 'g1',
              title: 'JS 搜索标题',
              subTitle: '作者甲',
              cover: 'https://example.invalid/c.jpg',
              tags: <String>['tag1', 'tag2'],
            ),
          ],
          subData: 7,
        );
      },
    ),
  );
  ComicSource.sources.add(source);
  return source;
}

AiToolExecutionContext _ctx() =>
    const AiToolExecutionContext(
        operationId: 'ai-js-tools-op', remainingImageSlots: 4);

OnlineComicDetail _jsDetail({String id = '12345'}) => OnlineComicDetail(
      sourceKey: _jsKey,
      target: 'js:$_jsKey:$id',
      id: id,
      title: 'JS 详情标题',
      author: '作者甲',
      uploader: '上传者',
      coverUrl: 'https://example.invalid/d.jpg',
      tags: const <String>['tag1'],
      description: '描述',
      pageCount: 12,
      chapterCount: 0,
      fetchedAt: _t0,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final savedSettings = List<String>.of(appdata.settings);
  final savedSources = List<ComicSource>.of(ComicSource.sources);
  late Directory workspace;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('ai_js_tools_');
    final appData = Directory(p.join(workspace.path, 'app'));
    await appData.create(recursive: true);
    App.dataPath = appData.path;
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDownAll(() async {
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } catch (_) {}
  });

  late List<({String keyword, int page, String option})> calls;

  setUp(() {
    calls = <({String keyword, int page, String option})>[];
    appdata.settings = List<String>.of(savedSettings);
    // 默认：JS 源能力开关开、已勾选绅士源、详情能力开。
    appdata.settings[aiCapabilityJsSourceSettingIndex] = '1';
    appdata.settings[aiJsSourceKeysSettingIndex] = '["$_jsKey"]';
    appdata.settings[aiCapabilityGetComicDetailSettingIndex] = '1';
    appdata.settings[aiCapabilityDownloadComicSettingIndex] = '1';
    ComicSource.sources.clear();
    _registerJsSource(calls);
    clearOnlineDetailInfoCache();
  });

  group('SearchOnlineTool · JS 自定源（127.C）', () {
    test('走 SearchPageData.openSession：关键词/页码原样、返回 items/source/maxPage', () async {
      final res = await const SearchOnlineTool()
          .execute({'source': _jsKey, 'keyword': '测试词', 'page': 2});
      expect(res.ok, isTrue, reason: res.message);
      expect(calls, [
        (keyword: '测试词', page: 2, option: ''),
      ], reason: 'jsOptions 留空 → 源默认（option 取 data.defaultOption）');
      final data = Map<String, Object?>.from(res.data! as Map);
      expect(data['source'], _jsKey);
      expect(data['page'], 2);
      expect(data['maxPage'], 7);
      final items = (data['items'] as List).cast<Map>();
      expect(items, hasLength(1));
      expect(items.single['id'], 'g1');
      expect(items.single['title'], 'JS 搜索标题');
      expect(items.single['author'], '作者甲');
      expect(items.single['coverUrl'], 'https://example.invalid/c.jpg');
      expect(items.single['tags'], ['tag1', 'tag2']);
    });

    test('未安装 / 无 searchPageData → 可读失败（不抛）', () async {
      final res = await const SearchOnlineTool()
          .execute({'source': 'custom_js_nope', 'keyword': 'x'});
      expect(res.ok, isFalse);
      expect(res.message, contains('unsupported source'));
    });

    test('停用 JS 源 → 可读失败', () async {
      appdata.settings[comicSourceSettingsIndex] = ComicSourceSettings(
        enabled: <String, bool>{_jsKey: false},
        r18SourcesVisible: true,
      ).encode();
      final res = await const SearchOnlineTool()
          .execute({'source': _jsKey, 'keyword': 'x'});
      expect(res.ok, isFalse);
      expect(res.message, contains('停用'));
    });

    test('schema enum：内置 6 源在前 + active JS 源动态追加；开关关 / 未选就不含', () {
      List<String> enumOf() {
        final schema = const SearchOnlineTool().parametersSchema;
        final props = schema['properties']! as Map;
        final source = props['source']! as Map;
        return (source['enum']! as List).cast<String>();
      }

      expect(enumOf(), [
        'picacg',
        'jm',
        'ehentai',
        'nhentai',
        'pixiv',
        'komiic',
        _jsKey,
      ]);
      appdata.settings[aiCapabilityJsSourceSettingIndex] = '0';
      expect(enumOf(), hasLength(6));
      expect(enumOf(), isNot(contains(_jsKey)));
    });
  });

  group('GetComicDetailTool · JS 自定源（127.D）', () {
    test('过源校验 → 统一入口 → JS 详情 JSON（不抛）', () async {
      final targets = <String>[];
      final tool = GetComicDetailTool(
        detailFetcher: (source, target) async {
          targets.add('$source|$target');
          return OnlineComicDetailFetchResult.success(_jsDetail());
        },
      );
      final res = await tool.executeWithContext(
          {'source': _jsKey, 'id': '12345'}, _ctx());
      expect(res.ok, isTrue, reason: res.message);
      expect(targets, ['$_jsKey|js:$_jsKey:12345'],
          reason: '统一入口把 JS target 规范化为 js:custom_js_<key>:<id>');
      final data = Map<String, Object?>.from(res.data! as Map);
      expect(data['source'], _jsKey);
      expect(data['id'], '12345');
      expect(data['title'], 'JS 详情标题');
      expect(data['author'], '作者甲');
      expect(data['uploader'], '上传者');
      expect(data['tags'], ['tag1']);
      expect(data['pageCount'], 12);
      expect(data['cover_status'], 'not_requested');
    });

    test('normalizeAiDetailId：JS 源 id 原样；js: 包装剥回裸 id；串源/残缺包装 → 空串', () {
      expect(normalizeAiDetailId(_jsKey, ' 12345 '), '12345');
      expect(normalizeAiDetailId(_jsKey, 'js:$_jsKey:12345'), '12345');
      expect(normalizeAiDetailId(_jsKey, 'a/b.c:1'), 'a/b.c:1');
      expect(normalizeAiDetailId(_jsKey, 'js:custom_js_other:12345'), '');
      expect(normalizeAiDetailId(_jsKey, 'js:$_jsKey:'), '');
      expect(normalizeAiDetailId(_jsKey, 'a\nb'), '');
    });

    test('JS 源能力关（未激活）：仍 unsupported source', () async {
      appdata.settings[aiCapabilityJsSourceSettingIndex] = '0';
      final tool = GetComicDetailTool(
        detailFetcher: (source, target) async =>
            OnlineComicDetailFetchResult.success(_jsDetail()),
      );
      final res = await tool.executeWithContext(
          {'source': _jsKey, 'id': '12345'}, _ctx());
      expect(res.ok, isFalse);
      expect(res.message, contains('unsupported source'));
    });
  });

  group('DownloadComicTool · JS 自定源（127.E 闸门）', () {
    test('schema enum：内置 6 源 + active JS 源', () {
      final schema = const DownloadComicTool().parametersSchema;
      final props = schema['properties']! as Map;
      final source = props['source']! as Map;
      final enumList = (source['enum']! as List).cast<String>();
      expect(enumList, [
        'picacg',
        'jm',
        'ehentai',
        'nhentai',
        'pixiv',
        'komiic',
        _jsKey,
      ]);
    });

    test('未激活 JS 源 → unsupported source（不取详情）', () async {
      appdata.settings[aiCapabilityJsSourceSettingIndex] = '0';
      var called = 0;
      final tool = DownloadComicTool(
        detailFetcher: (source, target) async {
          called++;
          return OnlineComicDetailFetchResult.success(_jsDetail());
        },
      );
      final res = await tool.execute({'source': _jsKey, 'id': '12345'});
      expect(res.ok, isFalse);
      expect(res.message, contains('unsupported source'));
      expect(called, 0);
    });
  });
}
