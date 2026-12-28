// 「网页登录默认地址」的四级推断：噪声过滤与可靠性顺序。
//
// ## 为什么单开一个文件
//
// `js_free_cookie_login_test.dart` 锁的是「用户粘贴的 Cookie 怎么写进 jar」，
// `js_generic_webview_login_test.dart` 锁的是「网页登录的界面与流程」。本文件只锁
// **推断本身**——尤其是两个真机上出现过的坑：
//
// 1. `jm.js` 里 `let url = "https://rup4a04-c02.tos-cn-hongkong.bytepluses.com/..."`，
//    那是**火山引擎对象存储**（源把域名列表 txt 放在上面），不是站点。曾经被当成
//    站点域名填进默认值。
// 2. `zaimanhua.js` 里 `https://git.nyne.dev/nyne/venera-configs/raw/branch/main/...`，
//    那是**源仓库的 git 地址**。同样曾被当成站点。
//
// 这两类必须被扫描函数丢掉——**宁可返回空让用户手填，也不返回错地址**：错地址
// 会让用户以为功能坏了，还得先删掉再手打。

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/cookie_domain_inference.dart';

void main() {
  group('scanHostFromSourceText：噪声必须被丢掉', () {
    test('jm 的对象存储地址不当站点（bytepluses / tos- 桶名）', () {
      const source = '''
        class Jm extends ComicSource {
          let url = "https://rup4a04-c02.tos-cn-hongkong.bytepluses.com/newsvr-2025.txt"
        }
      ''';
      expect(scanHostFromSourceText(source), isNull,
          reason: '对象存储不是站点；返回它会让「网页登录」打开一个 txt 文件');
    });

    test('zaimanhua 的源仓库 git 地址不当站点（/raw/ + git. 前缀）', () {
      const source = '''
        class Zaimanhua extends ComicSource {
          url = "https://git.nyne.dev/nyne/venera-configs/raw/branch/main/zaimanhua.js"
        }
      ''';
      expect(scanHostFromSourceText(source), isNull,
          reason: '源更新地址不是站点；打开它只会看到一个 js 文本');
    });

    test('CDN / 代码托管整域被丢掉', () {
      for (final url in const [
        'https://cdn.jsdelivr.net/gh/a/b.js',
        'https://raw.githubusercontent.com/a/b/main/x.js',
        'https://storage.googleapis.com/bucket/x.json',
      ]) {
        expect(scanHostFromSourceText('url = "$url"'), isNull, reason: url);
      }
    });

    test('黑名单按完整标签判定，不做子串包含', () {
      // `cross.example.com` 含 `oss` 子串，但 `cross` 不是 `oss` 标签，
      // 按子串判定会误杀一个合法站点。
      expect(scanHostFromSourceText('url = "https://cross.example.com/x"'),
          'cross.example.com');
    });

    test('registerWebsite 字面量优先于通用 url', () {
      const source = '''
        account = {
          registerWebsite: "https://www.manga2026.com/web/login/loginByAccount",
          url: "https://cdn.jsdelivr.net/gh/x/y.js",
        }
      ''';
      expect(scanHostFromSourceText(source), 'www.manga2026.com');
    });
  });

  group('scanHostFromSourceText：真会命中的形态', () {
    test('baseUrl 的字面量赋值（`=` 与 `:` 两种写法）', () {
      // ⚠️ 只认字面量。getter 形式的 `get baseUrl() { return \`https://\${x}\` }`
      // 是模板串拼出来的，扫描拿不到值——那种要靠第②级「执行源的 baseUrl」，
      // 不是静态扫描的职责。
      expect(scanHostFromSourceText('baseUrl = "https://komiic.com"'),
          'komiic.com');
      expect(scanHostFromSourceText('baseUrl: "https://komiic.com"'),
          'komiic.com');
    });

    test('路径含 /login 的绝对地址', () {
      expect(
        scanHostFromSourceText(
            'const res = await Network.get("https://komiic.com/api/login", {})'),
        'komiic.com',
      );
    });

    test('完全没有地址 → null（交给用户手填）', () {
      expect(scanHostFromSourceText('class A extends ComicSource {}'), isNull);
    });
  });

  group('从 registerWebsite 推断（最可靠的一级）', () {
    test('取 host，保留子域（不剥 api. 之类前缀）', () {
      final guess =
          guessCookieDomainFromRegisterWebsite('https://www.manga2026.com/web/login/x');
      expect(guess.host, 'www.manga2026.com');
      expect(guess.source, CookieDomainSource.registerWebsite);
    });

    test('空 / null → 空串，不猜', () {
      expect(guessCookieDomainFromRegisterWebsite(null).host, '');
      expect(guessCookieDomainFromRegisterWebsite('').host, '');
      expect(guessCookieDomainFromRegisterWebsite('   ').host, '');
    });
  });

  group('可靠性排序：数字越小越可信', () {
    test('registerWebsite < baseUrl < 设置默认值 < 源文件扫描 < 手填', () {
      final order = <CookieDomainSource>[
        CookieDomainSource.registerWebsite,
        CookieDomainSource.baseUrl,
        CookieDomainSource.settingDefault,
        CookieDomainSource.sourceTextScan,
        CookieDomainSource.none,
      ];
      for (var i = 1; i < order.length; i++) {
        expect(order[i].index, greaterThan(order[i - 1].index),
            reason: '${order[i]} 的可信度必须低于 ${order[i - 1]}');
        expect(order[i - 1].isMoreReliableThan(order[i]), isTrue,
            reason: '${order[i - 1]} 应比 ${order[i]} 更可信');
      }
    });

    test('每一级都有给用户看的来源说明', () {
      for (final source in CookieDomainSource.values) {
        expect(source.hint, isNotEmpty, reason: '$source 缺说明文案');
      }
    });
  });
}
