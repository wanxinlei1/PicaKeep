import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_search_core.dart';
import 'package:picakeep/tools/tags_translation.dart';

/// 本地搜索的「双向反查」与「NH 分类桶」契约（32 号计划 §13 / 审查 M2）。
///
/// 用户真机反馈两条：
/// 1. 填英文只有 EH 结果、NH 没有 —— 根因是 NH 下载把角色/原作留在
///    `categorizedTags`，而搜索词只遍历 `tags`（只有 Tags 桶）。
/// 2. 中文查询应能命中英文标签，英文查询也应能命中中文标签（双向反查）。
void main() {
  setUp(() {
    setTagTranslationsForTesting({
      'parody': {'blue archive': '蔚蓝档案'},
      'character': {
        'mari iochi': '伊落玛丽',
        'kikyou kiryuu': '桐生桔梗',
      },
    });
    appdata.localTagClickMode = 'zh';
    appdata.localSearchSmartMatch = false;
  });

  tearDown(() {
    resetTagTranslationsForTesting();
    appdata.localTagClickMode = 'zh';
    appdata.localSearchSmartMatch = false;
  });

  group('双向反查', () {
    test('英文查询经别名命中中文标签的作品', () {
      final item = NhentaiDownloadedComic(
        comicID: 'en-1',
        title: 'some work',
        tagList: const ['蔚蓝档案'],
      );
      final aliases = tagAliasesForTag('blue archive');
      expect(aliases, contains('蔚蓝档案'));
      expect(
        matchesLocalDownloadedItem(item, 'blue archive', aliases: aliases),
        isTrue,
      );
    });

    test('中文查询经别名命中英文标签的作品', () {
      final item = NhentaiDownloadedComic(
        comicID: 'zh-1',
        title: 'some work',
        tagList: const ['character:mari iochi'],
      );
      final aliases = tagAliasesForTag('伊落玛丽');
      expect(aliases, contains('mari iochi'));
      expect(
        matchesLocalDownloadedItem(item, '伊落玛丽', aliases: aliases),
        isTrue,
      );
    });

    test('不存在的译名不产生别名，也不会误命中', () {
      final item = NhentaiDownloadedComic(
        comicID: 'none-1',
        title: 'some work',
        tagList: const ['character:mari iochi'],
      );
      final aliases = tagAliasesForTag('完全不存在的名字');
      expect(
        matchesLocalDownloadedItem(item, '完全不存在的名字', aliases: aliases),
        isFalse,
      );
    });
  });

  group('NH 分类桶参与搜索', () {
    NhentaiDownloadedComic buildNh() => NhentaiDownloadedComic(
          comicID: 'nh-1',
          title: 'some work',
          tagList: const [],
          categorizedTags: const {
            'Characters': ['mari iochi'],
            'Parodies': ['blue archive'],
            'Artists': ['some artist'],
          },
        );

    test('categorizedTags 的 Characters 桶可被角色查询命中', () {
      expect(
        matchesLocalDownloadedItem(buildNh(), 'character:mari iochi'),
        isTrue,
      );
      // 外部来源常写复数 namespace，归一化后也应命中。
      expect(
        matchesLocalDownloadedItem(buildNh(), 'Characters:"mari iochi"'),
        isTrue,
      );
    });

    test('categorizedTags 的 Parodies / Artists 桶同样参与', () {
      expect(
        matchesLocalDownloadedItem(buildNh(), 'parody:blue archive'),
        isTrue,
      );
      expect(
        matchesLocalDownloadedItem(buildNh(), 'artist:some artist'),
        isTrue,
      );
    });

    test('裸值也能命中（不强制带 namespace）', () {
      expect(matchesLocalDownloadedItem(buildNh(), 'mari iochi'), isTrue);
    });

    test('没写进任何桶的值不会凭空命中', () {
      expect(matchesLocalDownloadedItem(buildNh(), 'not present'), isFalse);
    });
  });

  group('LocalLibraryComicItem 分类桶参与搜索（已下载页真实类型）', () {
    /// 已下载页拿到的是扫描期包装层 `LocalLibraryComicItem`：分类桶不在
    /// `tags` 里，而在 `sourceRowJson`（download.db 原始 json 列）的
    /// `categorizedTags` 键里。构造方式与真实扫描链路一致。
    LocalLibraryComicItem buildLocal({String? rowJson}) =>
        LocalLibraryComicItem(
          itemId: 'local_download::src::nhentai-1',
          originalId: 'nhentai-1',
          type: DownloadType.nhentai,
          name: 'some work',
          subTitle: '',
          tags: const <String>[],
          sourceDisplayName: 'NHentai',
          fileSystemPath: '/tmp/some-work',
          episodeFiles: const <int, List<String>>{},
          downloadedEps: const <int>[0],
          eps: const <String>['第一章'],
          localCoverPath: null,
          localStorageExists: true,
          canDelete: true,
          aliases: const <String>[],
          sourceRowJson: rowJson ??
              jsonEncode(<String, dynamic>{
                'comicID': '1',
                'title': 'some work',
                'tags': <String>[],
                'categorizedTags': <String, List<String>>{
                  'Characters': <String>['桐生桔梗'],
                  'Parodies': <String>['blue archive'],
                },
              }),
        );

    test('sourceRowJson 的 Characters 桶可被英文别名查询命中', () {
      final item = buildLocal();
      final aliases = tagAliasesForTag('kikyou kiryuu');
      expect(aliases, contains('桐生桔梗'));
      expect(
        matchesLocalDownloadedItem(item, 'kikyou kiryuu', aliases: aliases),
        isTrue,
      );
    });

    test('sourceRowJson 的 Characters 桶可被中文原名直接命中', () {
      expect(matchesLocalDownloadedItem(buildLocal(), '桐生桔梗'), isTrue);
    });

    test('Parodies 桶也参与，且坏 json / 无分类桶不会被误命中', () {
      expect(
        matchesLocalDownloadedItem(buildLocal(), 'parody:blue archive'),
        isTrue,
      );
      final broken = buildLocal(rowJson: '{not valid json');
      expect(matchesLocalDownloadedItem(broken, '桐生桔梗'), isFalse);
      final noBucket = buildLocal(
        rowJson:
            jsonEncode(<String, dynamic>{'comicID': '2', 'tags': <String>[]}),
      );
      expect(matchesLocalDownloadedItem(noBucket, '桐生桔梗'), isFalse);
    });
  });

  group('智能匹配（别名拆分）', () {
    test('关闭时严格原样返回，不改变既有行为', () {
      final aliases = tagAliasesForTag('mari iochi');
      final out = expandAliasesForSmartMatch(aliases, enabled: false);
      expect(identical(out, aliases), isTrue);
    });

    test('开启时补出多词别名的首词，可命中标题只有短名的作品', () {
      final aliases = tagAliasesForTag('伊落玛丽');
      final out = expandAliasesForSmartMatch(aliases, enabled: true);
      expect(out, contains('mari'));
      final item = NhentaiDownloadedComic(
        comicID: 'short-1',
        title: 'Mari no Zangesshitsu',
        tagList: const [],
      );
      // 关闭时：别名只有 `mari iochi`，标题缺 `iochi` → 不命中。
      expect(
        matchesLocalDownloadedItem(item, '伊落玛丽', aliases: aliases),
        isFalse,
      );
      // 开启时：补出 `mari` → 命中标题。
      expect(
        matchesLocalDownloadedItem(item, '伊落玛丽', aliases: out),
        isTrue,
      );
    });

    test('开启时也不会无限膨胀（上限 96 且首词长度 ≥3）', () {
      final aliases = List<String>.generate(200, (i) => 'ab word$i');
      final out = expandAliasesForSmartMatch(aliases, enabled: true);
      expect(out.length, lessThanOrEqualTo(96));
      // `ab` 长度 <3，不被拆出来。
      expect(out, isNot(contains('ab')));
    });
  });
}
