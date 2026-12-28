/// NH 详情页「已收藏」判定的回归测试（**HTML 兜底路径**；v2 API 主路径见
/// `nhentai_detail_favorite_api_test.dart`）。
///
/// 历史：
/// - 2026-12-14 登录内置 NH 后，从搜索页任意点一本进详情都显示「已收藏」。
///   旧写法 `document.querySelector("button#favorite > span.text")?.text != "Favorite"`
///   在选择器匹配不到时 `?.text` 为 null，`null != "Favorite"` 恒真；另外真实文案
///   带收藏数（`"Unfavorite (1596)"` / `"Favorite (1596)"`），精确比对 `"Favorite"`
///   也会把未收藏误判成已收藏。
/// - 2026-12-15 真机：登录后 `/g/` 能打开，但收藏态恒为 false（已收藏也显示未收藏）。
///   根因是 HTML 按钮结构/文案不可靠（浏览器已收藏文案是带计数的 `"Unfavorite (1596)"`）。
///   现改为 v2 `Check Favorite` 为主来源；HTML 按钮只在 API 不可用时兜底。
///
/// 本文件锁定兜底路径：
/// 1. 选择器缺失 → false；
/// 2. 文本为空 / 纯空白 → false；
/// 3. 文案为 "Favorite" / "Favorite (1596)" → false；
/// 4. 文案为 "Unfavorite" / "Unfavorite (1596)" → true；
/// 5. 未登录 → false（即使页面文案是 "Unfavorite"）；
/// 6. 没有 span.text 时回退整个按钮文本；未知文案保守判 false；
/// 7. `[NH Favorite]` 每条详情一条 INFO 日志，字段齐全且不泄露 token/cookie 值。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/res.dart';

/// 能通过详情页分类器（`#cover` + `div.tag-container`）的最小 gallery 夹具。
///
/// `favoriteButton` 是 `button#favorite` 的完整 HTML（null 表示页面上没有该按钮），
/// 用来构造「选择器缺失 / 文本为空 / 已收藏 / 未收藏 / 带收藏计数」等页面状态。
String _detailHtml({String? favoriteButton}) => '''
<html><body>
  <div id="cover" class="cover"><a href="/g/123456/1/"><img src="https://t.nhentai.net/galleries/123456/cover.jpg" /></a></div>
  <h1 class="title"><span class="pretty">Sample Favorite Title</span></h1>
  <div class="tag-container">Tags: <span class="name">big breasts</span></div>
  ${favoriteButton ?? ''}
</body></html>
''';

NhentaiNetwork _networkFor(String html) => NhentaiNetwork.forTesting(
      get: (url) async => Res(html, statusCode: 200),
    );

Future<bool> _favoriteOf(String html, {required bool logged}) async {
  final network = _networkFor(html)..logged = logged;
  final res = await network.getComicInfo('123456');
  expect(res.error, isFalse, reason: res.errorMessage ?? '');
  return res.data.favorite;
}

void main() {
  setUp(LogManager.clear);

  group('favorite 判定（v2 API 不可用时的 HTML 兜底，null 安全）', () {
    test('选择器缺失：页面上没有 button#favorite → false（旧实现会误报 true）', () async {
      expect(await _favoriteOf(_detailHtml(), logged: true), isFalse);
    });

    test('选择器缺失：button#favorite 存在但没有 span.text → false', () async {
      expect(
        await _favoriteOf(
          _detailHtml(favoriteButton: '<button id="favorite">Favorite</button>'),
          logged: true,
        ),
        isFalse,
      );
    });

    test('文本为空 / 纯空白 → false', () async {
      expect(
        await _favoriteOf(
          _detailHtml(favoriteButton: '<button id="favorite"><span class="text"></span></button>'),
          logged: true,
        ),
        isFalse,
      );
      expect(
        await _favoriteOf(
          _detailHtml(favoriteButton: '<button id="favorite"><span class="text">   </span></button>'),
          logged: true,
        ),
        isFalse,
      );
    });

    test('文案为 "Favorite" → false（已登录但未收藏）', () async {
      expect(
        await _favoriteOf(
          _detailHtml(favoriteButton: '<button id="favorite"><span class="text">Favorite</span></button>'),
          logged: true,
        ),
        isFalse,
      );
    });

    test('文案为 "Unfavorite" → true（已登录且已收藏，允许首尾空白）', () async {
      expect(
        await _favoriteOf(
          _detailHtml(favoriteButton: '<button id="favorite"><span class="text">Unfavorite</span></button>'),
          logged: true,
        ),
        isTrue,
      );
      expect(
        await _favoriteOf(
          _detailHtml(favoriteButton: '<button id="favorite"><span class="text"> Unfavorite </span></button>'),
          logged: true,
        ),
        isTrue,
      );
    });

    test('未登录 → false（即使页面文案是 "Unfavorite"）', () async {
      expect(
        await _favoriteOf(
          _detailHtml(favoriteButton: '<button id="favorite"><span class="text">Unfavorite</span></button>'),
          logged: false,
        ),
        isFalse,
      );
    });
  });

  group('HTML 文案兼容收藏计数（真实文案 "Unfavorite (1596)"）', () {
    test('"Unfavorite (1596)" → true', () async {
      expect(
        await _favoriteOf(
          _detailHtml(
              favoriteButton:
                  '<button id="favorite"><span class="text">Unfavorite (1596)</span></button>'),
          logged: true,
        ),
        isTrue,
      );
    });

    test('"Favorite (1596)" → false（旧 `!= "Favorite"` 会误报 true）', () async {
      expect(
        await _favoriteOf(
          _detailHtml(
              favoriteButton:
                  '<button id="favorite"><span class="text">Favorite (1596)</span></button>'),
          logged: true,
        ),
        isFalse,
      );
    });

    test('大小写与首尾空白不敏感', () async {
      expect(
        await _favoriteOf(
          _detailHtml(
              favoriteButton:
                  '<button id="favorite"><span class="text">  unfavorite (12) </span></button>'),
          logged: true,
        ),
        isTrue,
      );
      expect(
        await _favoriteOf(
          _detailHtml(
              favoriteButton:
                  '<button id="favorite"><span class="text">  favorite (12) </span></button>'),
          logged: true,
        ),
        isFalse,
      );
    });

    test('没有 span.text 时回退整个按钮文本（不猜 class/data 属性）', () async {
      expect(
        await _favoriteOf(
          _detailHtml(
              favoriteButton:
                  '<button id="favorite" class="btn-fav"><i class="heart"></i> Unfavorite (1596)</button>'),
          logged: true,
        ),
        isTrue,
      );
    });

    test('span.text 为空时回退按钮文本', () async {
      expect(
        await _favoriteOf(
          _detailHtml(
              favoriteButton:
                  '<button id="favorite"><span class="text"></span>Unfavorite (1596)</button>'),
          logged: true,
        ),
        isTrue,
      );
    });

    test('未知文案 → false（宁可漏报不误报）', () async {
      expect(
        await _favoriteOf(
          _detailHtml(
              favoriteButton:
                  '<button id="favorite"><span class="text">Add to favorites</span></button>'),
          logged: true,
        ),
        isFalse,
      );
    });
  });

  group('[NH Favorite] 诊断日志', () {
    test('每条详情一条 INFO；字段齐全且不含 token/cookie 值', () async {
      final network = _networkFor(_detailHtml(
          favoriteButton:
              '<button id="favorite"><span class="text">Unfavorite (1596)</span></button>'))
        ..logged = true;

      final res = await network.getComicInfo('123456');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      final logs =
          LogManager.logs.where((log) => log.title == 'NH Favorite').toList();
      expect(logs, hasLength(1));
      expect(logs.single.level, LogLevel.info);
      expect(
        logs.single.content,
        'id=123456 logged=true hasBtn=true hasSpanText=true '
        'text=Unfavorite (1596) htmlFavorite=true '
        'apiFavorited=unavailable(no-token) source=html cookieNames=[]',
      );
    });

    test('选择器缺失：hasBtn=false（旧实现此时会因 null 误判已收藏）', () async {
      final network = _networkFor(_detailHtml())..logged = true;

      await network.getComicInfo('123456');

      final log =
          LogManager.logs.singleWhere((log) => log.title == 'NH Favorite');
      expect(
        log.content,
        'id=123456 logged=true hasBtn=false hasSpanText=false text= '
        'htmlFavorite=false apiFavorited=unavailable(no-token) source=html '
        'cookieNames=[]',
      );
    });

    test('没有 span.text：附截断后的按钮 HTML（btnHtml），不泄露 token/cookie 值',
        () async {
      final network = _networkFor(_detailHtml(
          favoriteButton:
              '<button id="favorite" class="btn-fav" data-count="1596">Unfavorite (1596)</button>'))
        ..logged = true;

      await network.getComicInfo('123456');

      final log =
          LogManager.logs.singleWhere((log) => log.title == 'NH Favorite');
      expect(log.content, contains('hasBtn=true hasSpanText=false'));
      expect(log.content, contains('text=Unfavorite (1596)'));
      expect(log.content, contains('htmlFavorite=true'));
      expect(log.content, contains('source=html'));
      expect(
        log.content,
        contains(
            'btnHtml=<button id="favorite" class="btn-fav" data-count="1596">'
            'Unfavorite (1596)</button>'),
      );
    });

    test('按钮 HTML 截断到 200 字符以内', () async {
      final longAttr = List.filled(400, 'x').join();
      final network = _networkFor(_detailHtml(
          favoriteButton:
              '<button id="favorite" data-junk="$longAttr">Mystery</button>'))
        ..logged = true;

      await network.getComicInfo('123456');

      final log =
          LogManager.logs.singleWhere((log) => log.title == 'NH Favorite');
      final btnHtml = log.content.split('btnHtml=').last;
      expect(btnHtml, endsWith('...'));
      expect(btnHtml.length, lessThanOrEqualTo(204)); // 200 + "..."
      expect(log.content, contains('text=Mystery'));
      expect(log.content, contains('htmlFavorite=false'));
      expect(log.content, contains('source=html'));
    });
  });
}
