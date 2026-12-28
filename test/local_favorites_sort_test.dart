import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_sort.dart';
import 'package:shared_preferences/shared_preferences.dart';

FavoriteItem _item(
  String name, {
  required String target,
  String? time,
}) {
  final item = FavoriteItem(
    target: target,
    name: name,
    coverPath: '',
    author: 'author',
    type: FavoriteType.picacg,
    tags: const <String>[],
  );
  if (time != null) item.time = time;
  return item;
}

List<String> _names(List<FavoriteItem> items) =>
    <String>[for (final item in items) item.name];

List<String> _targets(List<FavoriteItem> items) =>
    <String>[for (final item in items) item.target];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('排序菜单模型（124 §124.1）', () {
    test('固定 7 项、标签唯一且覆盖用户选的 4 类', () {
      expect(LocalFavoritesSort.values.length, 7);
      final labels = <String>[
        for (final sort in LocalFavoritesSort.values) localFavoritesSortLabel(sort),
      ];
      expect(labels.toSet().length, 7);
      expect(labels, <String>[
        '默认',
        '名称 ↑',
        '名称 ↓',
        '加入时间 新→旧',
        '加入时间 旧→新',
        '已下载优先',
        '未下载优先',
      ]);
    });
  });

  group('sortLocalFavoriteItems', () {
    // 原顺序：乙(01-02) / 甲(01-03) / B(01-01) / 乙(12-31)
    final items = <FavoriteItem>[
      _item('乙', target: 'b', time: '2024-01-02 10:00:00'),
      _item('甲', target: 'a', time: '2024-01-03 10:00:00'),
      _item('B', target: 'c', time: '2024-01-01 10:00:00'),
      _item('乙', target: 'd', time: '2023-12-31 10:00:00'),
    ];
    // 已下载：a / b；未下载：c / d。
    bool isDownloaded(FavoriteItem item) =>
        item.target == 'a' || item.target == 'b';

    test('默认 = 原顺序，返回新列表且不改入参', () {
      final sorted = sortLocalFavoriteItems(
        items,
        LocalFavoritesSort.defaultOrder,
        isDownloaded: isDownloaded,
      );
      expect(_targets(sorted), <String>['b', 'a', 'c', 'd']);
      expect(identical(sorted, items), isFalse);
      expect(_targets(items), <String>['b', 'a', 'c', 'd']);
    });

    test('名称升序/降序按 Unicode 字面比较（B < 乙 < 甲），同键稳定', () {
      final asc = sortLocalFavoriteItems(
        items,
        LocalFavoritesSort.nameAsc,
        isDownloaded: isDownloaded,
      );
      // 'B'(0x42) < '乙'(0x4E59) < '甲'(0x7532)；两个「乙」保持原相对顺序 b 在 d 前。
      expect(_names(asc), <String>['B', '乙', '乙', '甲']);
      expect(_targets(asc), <String>['c', 'b', 'd', 'a']);

      final desc = sortLocalFavoriteItems(
        items,
        LocalFavoritesSort.nameDesc,
        isDownloaded: isDownloaded,
      );
      expect(_names(desc), <String>['甲', '乙', '乙', 'B']);
      expect(_targets(desc), <String>['a', 'b', 'd', 'c']);
    });

    test('加入时间 新→旧 / 旧→新', () {
      final newest = sortLocalFavoriteItems(
        items,
        LocalFavoritesSort.timeNewestFirst,
        isDownloaded: isDownloaded,
      );
      expect(_targets(newest), <String>['a', 'b', 'c', 'd']);

      final oldest = sortLocalFavoriteItems(
        items,
        LocalFavoritesSort.timeOldestFirst,
        isDownloaded: isDownloaded,
      );
      expect(_targets(oldest), <String>['d', 'c', 'b', 'a']);
    });

    test('已下载优先 / 未下载优先：组内保持原顺序', () {
      final downloadedFirst = sortLocalFavoriteItems(
        items,
        LocalFavoritesSort.downloadedFirst,
        isDownloaded: isDownloaded,
      );
      expect(_targets(downloadedFirst), <String>['b', 'a', 'c', 'd']);

      final notDownloadedFirst = sortLocalFavoriteItems(
        items,
        LocalFavoritesSort.notDownloadedFirst,
        isDownloaded: isDownloaded,
      );
      expect(_targets(notDownloadedFirst), <String>['c', 'd', 'b', 'a']);
    });

    test('空表 / 单元素直接返回等价顺序', () {
      expect(
        sortLocalFavoriteItems(const <FavoriteItem>[],
            LocalFavoritesSort.nameAsc,
            isDownloaded: isDownloaded),
        isEmpty,
      );
      final one = <FavoriteItem>[_item('A', target: 'x')];
      expect(
        _targets(sortLocalFavoriteItems(one, LocalFavoritesSort.nameDesc,
            isDownloaded: isDownloaded)),
        <String>['x'],
      );
    });

    test('全键相同的表在任意排序下都保持原顺序（稳定）', () {
      final same = <FavoriteItem>[
        _item('同名', target: '1', time: '2024-01-01 00:00:00'),
        _item('同名', target: '2', time: '2024-01-01 00:00:00'),
        _item('同名', target: '3', time: '2024-01-01 00:00:00'),
      ];
      for (final sort in LocalFavoritesSort.values) {
        final sorted = sortLocalFavoriteItems(
          same,
          sort,
          isDownloaded: (_) => true,
        );
        expect(_targets(sorted), <String>['1', '2', '3'],
            reason: '排序 ${sort.name} 必须稳定');
      }
    });
  });

  group('compareFavoriteTime', () {
    test('解析 ISO 风格时间；异常格式回退字符串比较', () {
      final a = _item('A', target: 'a', time: '2024-01-02 10:00:00');
      final b = _item('B', target: 'b', time: '2024-01-03 10:00:00');
      expect(compareFavoriteTime(a, b), lessThan(0));
      expect(compareFavoriteTime(b, a), greaterThan(0));

      final badA = _item('A', target: 'a', time: 'not-a-date');
      final badB = _item('B', target: 'b', time: 'zzz');
      expect(compareFavoriteTime(badA, badB), lessThan(0));
    });
  });

  group('排序偏好（全局 prefs，124 §124.1）', () {
    test('缺失 → 默认', () async {
      expect(await loadLocalFavoritesSort(), LocalFavoritesSort.defaultOrder);
    });

    test('写入后可读回，值为 enum.name（全局只存一份）', () async {
      await saveLocalFavoritesSort(LocalFavoritesSort.notDownloadedFirst);
      expect(
        await loadLocalFavoritesSort(),
        LocalFavoritesSort.notDownloadedFirst,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(localFavoritesSortPrefKey),
        'notDownloadedFirst',
      );
    });

    test('未知值 → 回落默认（不会因偏好损坏卡住收藏页）', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        localFavoritesSortPrefKey: 'future-unknown-sort',
      });
      expect(await loadLocalFavoritesSort(), LocalFavoritesSort.defaultOrder);
    });
  });
}
