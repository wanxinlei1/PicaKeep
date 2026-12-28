import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';

void main() {
  test('封面身份摘要忽略 EH 偏好 cookie 与 Cookie 顺序', () {
    final a = debugOnlineCoverHeadersKey({
      'Cookie': 'ipb_member_id=1; nw=0; sp=7; igneous=abc',
      'User-Agent': 'ua',
      'Referer': 'https://e-hentai.org',
    });
    final b = debugOnlineCoverHeadersKey({
      'Referer': 'https://e-hentai.org',
      'User-Agent': 'ua',
      'Cookie': 'igneous=abc; sp=7; ipb_member_id=1; nw=1',
    });
    expect(a, b, reason: 'nw/sp 与 Cookie 顺序不应影响封面身份摘要');

    final c = debugOnlineCoverHeadersKey({
      'Cookie': 'ipb_member_id=2; nw=0; igneous=abc',
      'User-Agent': 'ua',
      'Referer': 'https://e-hentai.org',
    });
    expect(c, isNot(a), reason: '登录账号变化必须改变身份摘要');

    final d = debugOnlineCoverHeadersKey({
      'Cookie': 'ipb_member_id=1; nw=0; igneous=xyz',
      'User-Agent': 'ua',
      'Referer': 'https://e-hentai.org',
    });
    expect(d, isNot(a), reason: 'igneous 变化必须改变身份摘要');
  });
}
