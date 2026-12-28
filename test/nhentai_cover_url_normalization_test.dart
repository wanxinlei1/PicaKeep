/// nhentai 导入封面双后缀归一的契约测试。
///
/// 背景（实测数据见 `lib/foundation/cover_url_normalizer.dart` 文件头）：
/// venera 导入的 nhentai 收藏 / 历史封面里，`cover.webp.webp`（735 条收藏 +
/// 463 条历史）与 `cover.jpg.webp`（38 条）必然 404；另有大量协议相对
/// `//t*.nhentai.net/...` 会被当成**本地文件路径**去找而落到占位符。
///
/// 本文件覆盖三层：
/// 1. 纯函数规则（`stripDuplicateImageExtension` / `normalizeNhentaiCoverUrl`）；
/// 2. 旧数据读取兜底（`FavoriteItem.fromRow` / `History.fromRow` / 主构造 /
///    `fromJson` / `fromMap`）——已入库的旧行不改库，读出即干净；
/// 3. 不误伤：正常 nhentai 地址、带 query 的地址、非 nhentai 域的地址原样。
///
/// 「新导入落库即干净」的导入级断言在 `venera_import_service_test.dart`。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/cover_url_normalizer.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

/// 真实数据包里的样例（nhentai 封面 / 历史 cover 原值）。
const String _webpWebp =
    'https://t3.nhentai.net/galleries/3253883/cover.webp.webp';
const String _jpgWebp =
    'https://t9.nhentai.net/galleries/3384078/cover.jpg.webp';
const String _protocolRelativeWebpWebp =
    '//t1.nhentai.net/galleries/3469069/cover.webp.webp';

/// 造一行「收藏表旧行」的 [Row]，模拟已经入库、还没被重新导入的旧数据。
FavoriteItem _favoriteFromOldRow(String coverPath, {int? type}) {
  final db = sqlite3.openInMemory();
  try {
    db.execute(
      'CREATE TABLE favorites (target TEXT, name TEXT, author TEXT, '
      'type INTEGER, tags TEXT, cover_path TEXT, time TEXT)',
    );
    db.execute(
      'INSERT INTO favorites VALUES (?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        '622086',
        '标题',
        '作者',
        type ?? FavoriteType.nhentai.key,
        'a,b',
        coverPath,
        '2026-12-06 23:00:00',
      ],
    );
    return FavoriteItem.fromRow(db.select('SELECT * FROM favorites').first);
  } finally {
    db.dispose();
  }
}

/// 造一行「历史表旧行」的 [History]，与上面同理。
History _historyFromOldRow(String cover, {int? type}) {
  final db = sqlite3.openInMemory();
  try {
    db.execute(
      'CREATE TABLE history (target TEXT, title TEXT, subtitle TEXT, '
      'cover TEXT, time INTEGER, type INTEGER, ep INTEGER, page INTEGER, '
      'readEpisode TEXT, max_page INTEGER)',
    );
    db.execute(
      'INSERT INTO history VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        '622086',
        '标题',
        '',
        cover,
        1700000000,
        type ?? HistoryType.nhentai.value,
        1,
        2,
        '',
        10,
      ],
    );
    return History.fromRow(db.select('SELECT * FROM history').first);
  } finally {
    db.dispose();
  }
}

void main() {
  // 生产代码与测试都直接用 package:sqlite3；Windows 必须指到仓库自带 DLL，
  // 否则 openInMemory 抛 "DynamicLibrary not found"（与历史/收藏测试一致）。
  setUpAll(() {
    if (Platform.isWindows) {
      sqlite_open.open.overrideFor(
        sqlite_open.OperatingSystem.windows,
        () => DynamicLibrary.open(
          '${Directory.current.path}/windows/sqlite3.dll',
        ),
      );
    }
  });

  group('stripDuplicateImageExtension（纯函数：只动末尾重复扩展名）', () {
    test('cover.webp.webp → cover.webp', () {
      expect(
        stripDuplicateImageExtension('cover.webp.webp'),
        'cover.webp',
      );
    });

    test('cover.jpg.webp → cover.jpg（被追加的是 webp，前半段才是站点原值）', () {
      expect(
        stripDuplicateImageExtension('cover.jpg.webp'),
        'cover.jpg',
      );
    });

    test('cover.jpg / cover.webp / cover.png 原样返回', () {
      expect(stripDuplicateImageExtension('cover.jpg'), 'cover.jpg');
      expect(stripDuplicateImageExtension('cover.webp'), 'cover.webp');
      expect(stripDuplicateImageExtension('cover.png'), 'cover.png');
    });

    test('同扩展名重复（cover.jpg.jpg / cover.png.png）也去重', () {
      expect(stripDuplicateImageExtension('cover.jpg.jpg'), 'cover.jpg');
      expect(stripDuplicateImageExtension('cover.png.png'), 'cover.png');
      expect(stripDuplicateImageExtension('cover.jpeg.webp'), 'cover.jpeg');
    });

    test('多重追加（cover.webp.webp.webp）收敛到一个扩展名', () {
      expect(
        stripDuplicateImageExtension('cover.webp.webp.webp'),
        'cover.webp',
      );
    });

    test('协议相对地址不动前缀，只去末尾重复扩展名', () {
      expect(
        stripDuplicateImageExtension('//t1.nhentai.net/galleries/1/cover.webp.webp'),
        '//t1.nhentai.net/galleries/1/cover.webp',
      );
    });

    test('不同扩展名的组合保守不处理（合法转码命名，不是追加）', () {
      for (final value in const <String>[
        'cover.png.jpg',
        'cover.webp.jpg',
        'cover.jpg.png',
        'cover.jpeg.jpg',
      ]) {
        expect(stripDuplicateImageExtension(value), value, reason: value);
      }
    });

    test('空串、无扩展名、非图片结尾原样', () {
      expect(stripDuplicateImageExtension(''), '');
      expect(stripDuplicateImageExtension('cover'), 'cover');
      expect(stripDuplicateImageExtension('a/b.webp.webp.txt'), 'a/b.webp.webp.txt');
      expect(stripDuplicateImageExtension('a/b.webp'), 'a/b.webp');
    });

    test('大小写不敏感（.WEBP.WEBP 也去重）', () {
      expect(
        stripDuplicateImageExtension('cover.WEBP.WEBP'),
        'cover.WEBP',
      );
    });
  });

  group('normalizeNhentaiCoverUrl（nhentai 域入口：补 scheme + 去重）', () {
    test('绝对地址双后缀 → 单后缀', () {
      expect(normalizeNhentaiCoverUrl(_webpWebp),
          'https://t3.nhentai.net/galleries/3253883/cover.webp');
    });

    test('cover.jpg.webp → cover.jpg', () {
      expect(normalizeNhentaiCoverUrl(_jpgWebp),
          'https://t9.nhentai.net/galleries/3384078/cover.jpg');
    });

    test('协议相对 + 双后缀 → https + 单后缀', () {
      expect(normalizeNhentaiCoverUrl(_protocolRelativeWebpWebp),
          'https://t1.nhentai.net/galleries/3469069/cover.webp');
    });

    test('协议相对 + 单后缀只补 https（扩展名不变）', () {
      expect(
        normalizeNhentaiCoverUrl('//t1.nhentai.net/galleries/1/cover.jpg'),
        'https://t1.nhentai.net/galleries/1/cover.jpg',
      );
      expect(
        normalizeNhentaiCoverUrl('//t4.nhentai.net/galleries/1/cover.webp'),
        'https://t4.nhentai.net/galleries/1/cover.webp',
      );
    });

    test('正常 nhentai 封面地址原样', () {
      for (final value in const <String>[
        'https://t3.nhentai.net/galleries/3253883/cover.jpg',
        'https://t3.nhentai.net/galleries/3253883/cover.webp',
        'https://t3.nhentai.net/galleries/3253883/cover.png',
        'https://i3.nhentai.net/galleries/3731454/1.webp',
      ]) {
        expect(normalizeNhentaiCoverUrl(value), value, reason: value);
      }
    });

    test('非 nhentai 域：双后缀也不动', () {
      expect(
        normalizeNhentaiCoverUrl(
            'https://t4.wnimg1.ru/galleries/1/cover.webp.webp'),
        'https://t4.wnimg1.ru/galleries/1/cover.webp.webp',
      );
      expect(
        normalizeNhentaiCoverUrl('https://example.com/a/cover.jpg.webp'),
        'https://example.com/a/cover.jpg.webp',
      );
      expect(
        normalizeNhentaiCoverUrl('https://nhentai.example.com/a/cover.webp.webp'),
        'https://nhentai.example.com/a/cover.webp.webp',
        reason: '后缀相同但域名不是 nhentai.net',
      );
    });

    test('非 nhentai 域的协议相对地址原样（不替别的源补 scheme）', () {
      expect(
        normalizeNhentaiCoverUrl('//cdn.example.com/a/cover.webp'),
        '//cdn.example.com/a/cover.webp',
      );
      expect(
        normalizeNhentaiCoverUrl('//cdn.example.com/a/cover.webp.webp'),
        '//cdn.example.com/a/cover.webp.webp',
      );
    });

    test('带 query 的正常地址原样（不误伤）', () {
      const value =
          'https://jcomic-content.example.r2.cloudflarestorage.com/x/abc?X-Amz-Signature=deadbeef';
      expect(normalizeNhentaiCoverUrl(value), value);
      expect(
        normalizeNhentaiCoverUrl('https://t3.nhentai.net/g/1/cover.webp?k=1'),
        'https://t3.nhentai.net/g/1/cover.webp?k=1',
      );
    });

    test('带 query 的双后缀不猜测（保持原样，实测数据无此形态）', () {
      const value = 'https://t3.nhentai.net/g/1/cover.webp.webp?k=1';
      expect(normalizeNhentaiCoverUrl(value), value);
    });

    test('协议相对 + query + 单扩展名：补 https 并保留 query', () {
      expect(
        normalizeNhentaiCoverUrl('//t1.nhentai.net/g/1/cover.jpg?k=1'),
        'https://t1.nhentai.net/g/1/cover.jpg?k=1',
      );
    });

    test('nhentai 非封面路径（详情页 / 根域）原样', () {
      for (final value in const <String>[
        'https://nhentai.net/g/622086/',
        'https://www.nhentai.net/g/622086/',
        'https://nhentai.net/',
      ]) {
        expect(normalizeNhentaiCoverUrl(value), value, reason: value);
      }
    });

    test('空串与首尾空白', () {
      expect(normalizeNhentaiCoverUrl(''), '');
      expect(normalizeNhentaiCoverUrl('   '), '');
      expect(
        normalizeNhentaiCoverUrl('  $_webpWebp  '),
        'https://t3.nhentai.net/galleries/3253883/cover.webp',
      );
    });

    test('大写 host 也命中（host 判定大小写不敏感）', () {
      expect(
        normalizeNhentaiCoverUrl(
            'https://T3.NHENTAI.NET/galleries/1/cover.webp.webp'),
        'https://t3.nhentai.net/galleries/1/cover.webp',
      );
    });
  });

  group('旧数据读取兜底：FavoriteItem', () {
    test('fromRow：已入库的双后缀行读出即归一（不改库）', () {
      final item = _favoriteFromOldRow(_webpWebp);
      expect(item.coverPath,
          'https://t3.nhentai.net/galleries/3253883/cover.webp');
    });

    test('fromRow：cover.jpg.webp → cover.jpg', () {
      final item = _favoriteFromOldRow(_jpgWebp);
      expect(item.coverPath,
          'https://t9.nhentai.net/galleries/3384078/cover.jpg');
    });

    test('fromRow：协议相对行读出即补 https', () {
      final item = _favoriteFromOldRow(_protocolRelativeWebpWebp);
      expect(item.coverPath,
          'https://t1.nhentai.net/galleries/3469069/cover.webp');
    });

    test('fromRow：正常 nhentai 行与其它源行不被改写', () {
      expect(
        _favoriteFromOldRow('https://t3.nhentai.net/galleries/1/cover.jpg')
            .coverPath,
        'https://t3.nhentai.net/galleries/1/cover.jpg',
      );
      expect(
        _favoriteFromOldRow('https://t4.wnimg1.ru/galleries/1/cover.webp.webp')
            .coverPath,
        'https://t4.wnimg1.ru/galleries/1/cover.webp.webp',
        reason: '非 nhentai 源的地址必须原样',
      );
    });

    test('主构造归一（收藏页 / 远程收藏 / 搜索 / AI 工具等入口共用）', () {
      final item = FavoriteItem(
        target: '622086',
        name: '标题',
        coverPath: _webpWebp,
        author: '作者',
        type: FavoriteType.nhentai,
        tags: const <String>[],
      );
      expect(item.coverPath,
          'https://t3.nhentai.net/galleries/3253883/cover.webp');
      // toJson 转出（备份 / 转库）也是干净值。
      expect(item.toJson()['coverPath'],
          'https://t3.nhentai.net/galleries/3253883/cover.webp');
    });

    test('fromJson 归一', () {
      final item = FavoriteItem.fromJson(<String, dynamic>{
        'name': '标题',
        'author': '作者',
        'type': FavoriteType.nhentai.key,
        'tags': <String>['a'],
        'target': '622086',
        'coverPath': _protocolRelativeWebpWebp,
        'time': '2026-12-06 23:00:00',
      });
      expect(item.coverPath,
          'https://t1.nhentai.net/galleries/3469069/cover.webp');
    });
  });

  group('旧数据读取兜底：History', () {
    test('fromRow：已入库的双后缀行读出即归一（不改库）', () {
      final item = _historyFromOldRow(_webpWebp);
      expect(item.cover,
          'https://t3.nhentai.net/galleries/3253883/cover.webp');
    });

    test('fromRow：协议相对行读出即补 https', () {
      final item = _historyFromOldRow(_protocolRelativeWebpWebp);
      expect(item.cover,
          'https://t1.nhentai.net/galleries/3469069/cover.webp');
    });

    test('fromRow：其它源与正常地址不被改写', () {
      expect(
        _historyFromOldRow('https://t4.wnimg1.ru/galleries/1/cover.webp.webp')
            .cover,
        'https://t4.wnimg1.ru/galleries/1/cover.webp.webp',
      );
      expect(
        _historyFromOldRow('https://t3.nhentai.net/galleries/1/cover.jpg')
            .cover,
        'https://t3.nhentai.net/galleries/1/cover.jpg',
      );
    });

    test('fromMap（旧 JSON 导入路径）同样归一', () {
      final item = History.fromMap(<String, dynamic>{
        'type': HistoryType.nhentai.value,
        'time': 1700000000,
        'title': '标题',
        'subtitle': '',
        'cover': _webpWebp,
        'ep': 1,
        'page': 1,
        'target': '622086',
        'readEpisode': <int>[1],
        'max_page': 10,
      });
      expect(item.cover,
          'https://t3.nhentai.net/galleries/3253883/cover.webp');
    });
  });
}
