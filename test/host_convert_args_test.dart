/// Convert 宿主函数的参数宽容度契约测试。
///
/// 背景（2026-12-08 真机）：`hmacString` 收字节时报
/// 「Invalid argument (args[0]): hmacString 需要字符串参数: _Uint8List」，
/// picacg / copy_manga 两个源的**登录**因此直接崩在签名一步。根因是宿主按函数名
/// 把 key/value 当字符串硬取，而真实源传的是 `encodeUtf8` / `decodeBase64` 的结果。
///
/// 这里锁两层：
/// 1. `hmacString` / `hmac` **同时**接受 String、`Uint8List`、`List<int>` 与
///    `List<dynamic>`（JS 桥的形态），且四种形态结果一致——回归直接崩的那条路径；
/// 2. 已核过「源实际会喂字节」的函数保持宽容、核对过「源只会喂字符串」的函数
///    保持严格。§10 的体检表说明哪些函数不改成宽容：不为了统一而放宽。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/host/host_convert.dart';

/// 构造一条与 init.js 同形的 convert 消息（`args` 就是 JS 数组落地后的 List）。
///
/// 不用 `Map<String, dynamic>` 字面量是为了让调用处离真实消息形态更近，
/// 也顺带覆盖 `hostConvert` 对 `Map<dynamic, dynamic>` 的签名。
Map<dynamic, dynamic> _msg(String func, List<dynamic> args) => {
      'method': 'convert',
      'func': func,
      'args': args,
    };

/// `picacg.js:16-22` 的签名算法，原样搬自源：key 与 data 都先 `encodeUtf8`。
String _picacgSignature(String data) {
  const key = r'~d}$Q7$eIni=V)9\RK/P.RM4;9[7|@/CA}b~OW!3?EV`:<>M7pddUBL5n|0/*Cn';
  final s = utf8.encode(key);
  final h = utf8.encode(data.toLowerCase());
  return hostConvert(_msg('hmacString', [s, h, 'sha256']))! as String;
}

void main() {
  group('hmacString / hmac 收字节（真机崩溃的直接路径）', () {
    test('两个参数都是 Uint8List：不抛错，结果与参考实现一致', () {
      final key = utf8.encode('secret-key');
      final value = utf8.encode('hello world');

      final hex = hostConvert(
        _msg('hmacString', [Uint8List.fromList(key), Uint8List.fromList(value), 'sha256']),
      );
      final expected = Hmac(sha256, key).convert(value).toString();
      expect(hex, expected);
      expect(hex, isA<String>());
      expect((hex! as String).length, 64);
    });

    test('picacg 真实算法（encodeUtf8 两个参数）算出的签名与参考 hmac 同值', () {
      // 固定的 data，避开 nonce/time 的不确定性。
      const data = 'auth/sign-in1699999999abcPOSTC69BAF41DA5ABD1FFEDC6D2FEA56B';
      const key = r'~d}$Q7$eIni=V)9\RK/P.RM4;9[7|@/CA}b~OW!3?EV`:<>M7pddUBL5n|0/*Cn';
      final expected = Hmac(sha256, utf8.encode(key))
          .convert(utf8.encode(data.toLowerCase()))
          .toString();
      expect(_picacgSignature(data), expected);
    });

    test('copy_manga 形态：key 是 decodeBase64 的字节、value 是 encodeUtf8 的字节', () {
      const secret = 'M2FmMDg1OTAzMTEwMzJlZmUwNjYwNTUwYTA1NjNhNTM=';
      final key = base64Decode(secret);
      final value = utf8.encode('1700000000');

      final hex = hostConvert(_msg('hmacString', [key, value, 'sha256']));
      expect(hex, Hmac(sha256, key).convert(value).toString());
    });

    test('binary key 不会被当成 UTF-8 文本二次编解码（含非 ASCII 与 0 字节）', () {
      // 若把字节误当字符串处理，非法 UTF-8 会抛错或改变长度，结果必然不同。
      final key = Uint8List.fromList([0x00, 0xff, 0x80, 0x41, 0x00]);
      final value = Uint8List.fromList([0xde, 0xad, 0xbe, 0xef]);

      final hex = hostConvert(_msg('hmacString', [key, value, 'sha1']));
      expect(hex, Hmac(sha1, key).convert(value).toString());
    });

    test('hmac 回原始摘要字节，与 hmacString 的 hex 为同一摘要', () {
      final key = utf8.encode('k');
      final value = utf8.encode('v');

      final bytes = hostConvert(
        _msg('hmac', [Uint8List.fromList(key), Uint8List.fromList(value), 'sha512']),
      );
      final hex = hostConvert(
        _msg('hmacString', [Uint8List.fromList(key), Uint8List.fromList(value), 'sha512']),
      );
      expect(bytes, isA<Uint8List>());
      expect(toHex(bytes! as Uint8List), hex);
    });
  });

  group('hmacString / hmac 收字符串（历史形态，不能被这次修改弄坏）', () {
    test('两个参数都是 String', () {
      final hex = hostConvert(_msg('hmacString', ['secret-key', 'hello world', 'sha256']));
      expect(hex, Hmac(sha256, utf8.encode('secret-key')).convert(utf8.encode('hello world')).toString());
    });

    test('String 与字节混用：String 按 UTF-8 取字节，结果与全字节形态相同', () {
      final mixed = hostConvert(
        _msg('hmacString', ['secret-key', utf8.encode('hello world'), 'sha256']),
      );
      final allBytes = hostConvert(
        _msg('hmacString', [
          utf8.encode('secret-key'),
          utf8.encode('hello world'),
          'sha256',
        ]),
      );
      final allStrings = hostConvert(
        _msg('hmacString', ['secret-key', 'hello world', 'sha256']),
      );
      expect(mixed, allBytes);
      expect(mixed, allStrings);
    });

    test('字符串形态的 hmac 也回原始摘要字节', () {
      final bytes = hostConvert(_msg('hmac', ['a', 'b', 'md5']));
      expect(bytes, Hmac(md5, utf8.encode('a')).convert(utf8.encode('b')).bytes);
    });

    test('四个算法名都被接受', () {
      for (final name in ['md5', 'sha1', 'sha256', 'sha512']) {
        expect(() => hostConvert(_msg('hmacString', ['k', 'v', name])), returnsNormally,
            reason: name);
      }
    });
  });

  group('hmac 的严格面（不为了宽容而宽容）', () {
    test('hash 名必须给：少一个参数仍报错，不会猜默认算法', () {
      expect(
        () => hostConvert(_msg('hmacString', ['k', 'v'])),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('多传参数仍报错（真实源全部恰好 3 个）', () {
      expect(
        () => hostConvert(_msg('hmacString', ['k', 'v', 'sha256', 'extra'])),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('hash 名不是字符串时报错，而不是按字节去猜', () {
      expect(
        () => hostConvert(_msg('hmacString', ['k', 'v', utf8.encode('sha256')])),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('未知 hash 名报错（既有契约：不让源拿到错误签名继续发请求）', () {
      expect(
        () => hostConvert(_msg('hmacString', ['k', 'v', 'sha3'])),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('体检后保持不变的函数（防止日后被误改成宽容或误改窄）', () {
    test('encodeUtf8 收字符串（源全是字面量），收字节仍报错', () {
      expect(hostConvert(_msg('encodeUtf8', ['中文'])), utf8.encode('中文'));
      expect(
        () => hostConvert(_msg('encodeUtf8', [utf8.encode('a')])),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('md5 / sha256 收字节也收字符串（源两种都有：jm 传字节、hitomi 传字节）', () {
      final bytes = md5.convert(utf8.encode('abc')).bytes;
      expect(hostConvert(_msg('md5', [utf8.encode('abc')])), bytes);
      expect(hostConvert(_msg('md5', ['abc'])), bytes);
      expect(
        hostConvert(_msg('sha256', [utf8.encode('abc')])),
        sha256.convert(utf8.encode('abc')).bytes,
      );
    });

    test('decodeBase64 收字符串回字节，非法 base64 报 ArgumentError', () {
      expect(hostConvert(_msg('decodeBase64', ['aGVsbG8='])), utf8.encode('hello'));
      expect(
        () => hostConvert(_msg('decodeBase64', ['不是 base64!!'])),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('encodeBase64 收字节（源全是 encodeUtf8 的结果），字符串同样接受', () {
      expect(hostConvert(_msg('encodeBase64', [utf8.encode('hello')])), 'aGVsbG8=');
      expect(hostConvert(_msg('encodeBase64', ['hello'])), 'aGVsbG8=');
    });

    test('hexEncode 收字节（源全是 md5 的结果），不接受字符串', () {
      expect(hostConvert(_msg('hexEncode', [Uint8List.fromList([0, 15, 255])])), '000fff');
      expect(
        () => hostConvert(_msg('hexEncode', ['abc'])),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('decodeUtf8 收字节；字节数不对时报错', () {
      expect(hostConvert(_msg('decodeUtf8', [utf8.encode('中文')])), '中文');
      expect(
        () => hostConvert(_msg('decodeUtf8', [[0xc3]])),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('decryptAes* 的参数个数（源全部没传 padding，不能收紧）', () {
    // 16 字节全零密文 + 16 字节 key：ecb 传 2 个、cbc/cfb/ofb 传 3 个都合法。
    final data = Uint8List(16);
    final key = Uint8List(16);

    test('ecb 两参形态（jm.js:237）合法', () {
      expect(hostConvert(_msg('decryptAesEcb', [data, key])), isA<Uint8List>());
    });

    test('cbc 三参形态（ccc.js:636/652）合法', () {
      expect(hostConvert(_msg('decryptAesCbc', [data, key, Uint8List(16)])), isA<Uint8List>());
    });

    test('init.js 把 padding 作为 undefined 传进来时（长度仍是 3）不崩', () {
      // init.js 的 decryptAesEcb(data, key, padding) 在只传两个实参时 args[2] 是 null，
      // 但数组长度由源的调用形态决定；两种都不能崩。
      expect(hostConvert(_msg('decryptAesEcb', [data, key, null])), isA<Uint8List>());
    });
  });
}
