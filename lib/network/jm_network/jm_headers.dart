import 'dart:convert';
import 'dart:typed_data';
import 'package:picakeep/base.dart';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/ecb.dart';

// ── JM API 域名清单默认值（单一来源）────────────────────────────────────────
//
// 为什么放在这里、且只放一份：这份清单有两个消费点——`lib/base.dart` 的
// settings[85] 默认值和 `JmNetwork._domains` 的 fallback；历史上两处各写一份，
// 结果随官方换血各自漂移（30 计划 §3.1 F1，内置 4 域已全部失效）。放
// `jm_headers.dart` 是因为它本就是 JM 的协议/服务配置常量层（UA、版本、加密
// secret 都在此），依赖面小，`base.dart` 与网络层都能直接引用；若放
// `jm_network.dart`，`base.dart` 为了取一个字符串要连带引入 dio、cookie、
// settings 持久化等一大团依赖，循环更重。
//
// 官方清单来源：bytepluses `newsvr-2025.txt` 解密结果（2026-11-29 实测
// `www.cdnbtd.cc / www.cdnutc.cc / www.cdngwc.net / www.cdngwc.club`），
// 原项目同样只取前 4 个。今后官方换血时**只改这一行**。
const String kDefaultJmApiDomains =
    'www.cdnbtd.cc,www.cdnutc.cc,www.cdngwc.net,www.cdngwc.club';

/// 更新前（≤1.10.0）的内置清单，**只用于「首次使用」判定，不是可用地址**。
///
/// 2026-11-29 实测 4 个域名全部失效（2 个 Cloudflare 403、2 个域名停放页）。
/// 保留它是因为老用户的 settings[85] 里仍是这个值，启动预热必须能识别出
/// 「用户从未手动改过域名」并触发一次官方清单拉取（30 计划 §8-5）。
const String kLegacyJmApiDomains =
    'www.cdntwice.org,www.cdnsha.org,www.cdnaspa.cc,www.cdnntr.cc';

const String _jmAuthKey = '18comicAPPContent';
const String kJmSecret = '185Hcomic3PAPP7R';
const String _jmPkgName = 'com.example.app';
const String jmAppVersion = '2.0.11';
String validatedJmAppVersion(String? value) =>
    RegExp(r'^\d{1,3}\.\d{1,3}\.\d{1,4}$').hasMatch(value ?? '')
        ? value!
        : jmAppVersion;
String get currentJmAppVersion =>
    validatedJmAppVersion(appdata.settings.elementAtOrNull(89));

String get _ua => 'Mozilla/5.0 (Linux; Android 10; K; wv) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Version/4.0 Chrome/138.0.0.0 Mobile Safari/537.36';

String get jmImgUA => 'Dalvik/2.1.0 (Linux; Android 10; K)';

Map<String, String> getJmBaseHeaders() => {
      'Accept': '*/*',
      'Accept-Encoding': 'gzip, deflate, br',
      'Accept-Language': 'zh-CN,zh;q=0.9,en-US;q=0.8,en;q=0.7',
      'Connection': 'keep-alive',
      'Origin': 'https://localhost',
      'Referer': 'https://localhost/',
      'Sec-Fetch-Dest': 'empty',
      'Sec-Fetch-Mode': 'cors',
      'Sec-Fetch-Site': 'cross-site',
      'X-Requested-With': _jmPkgName,
    };

Map<String, String> getJmImgHeaders() => {
      'Accept':
          'image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8',
      // Dart IO autoUncompress supports gzip only; API headers stay unchanged.
      'Accept-Encoding': 'gzip',
      'Accept-Language': 'zh-CN,zh;q=0.9,en-US;q=0.8,en;q=0.7',
      'Connection': 'keep-alive',
      'Referer': 'https://localhost/',
      'User-Agent': _ua,
      'X-Requested-With': _jmPkgName,
    };

BaseOptions getJmApiOptions(int time, {bool post = false}) {
  final token = md5.convert(const Utf8Encoder().convert('$time$_jmAuthKey'));
  return BaseOptions(
    receiveDataWhenStatusError: true,
    connectTimeout: const Duration(seconds: 20),
    receiveTimeout: const Duration(seconds: 30),
    responseType: ResponseType.bytes,
    headers: {
      ...getJmBaseHeaders(),
      'Authorization': 'Bearer',
      'Sec-Fetch-Storage-Access': 'active',
      'token': token.toString(),
      'tokenparam': '$time,$currentJmAppVersion',
      'user-agent': _ua,
      if (post) 'Content-Type': 'application/x-www-form-urlencoded',
    },
  );
}

/// AES-ECB 解密：base64 → 解密 → utf8 → 找最后一个 } 或 ] 截断
String convertJmData(String input, String secret) {
  final key = md5.convert(const Utf8Encoder().convert(secret));
  final data = base64Decode(input);
  final cipher = ECBBlockCipher(AESEngine())
    ..init(false, KeyParameter(const Utf8Encoder().convert(key.toString())));
  var offset = 0;
  final plain = Uint8List(data.length);
  while (offset < data.length) {
    offset += cipher.processBlock(data, offset, plain, offset);
  }
  final res = const Utf8Decoder(allowMalformed: true).convert(plain);
  var i = res.length - 1;
  for (; i >= 0; i--) {
    if (res[i] == '}' || res[i] == ']') break;
  }
  return res.substring(0, i + 1);
}
