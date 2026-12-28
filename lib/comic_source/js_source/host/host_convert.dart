// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/asn1.dart';
import 'package:pointycastle/export.dart' hide Digest;

/// 处理 JS 漫画源通过 sendMessage 发来的 Convert 方法，返回回传给 JS 的结果。
///
/// 必须保持同步：flutter_qjs 对同步返回值直接回传，返回 Future 会让 JS 侧拿到
/// Promise，源里的 `Convert.md5(...)` 会变成 `[object Promise]`。
/// 字节参数同时接受 [Uint8List]、`List<int>` 和 JS 桥常见的 `List<dynamic>`；
/// 未知 func 抛 [UnsupportedError]，参数缺失或非法抛 [ArgumentError]，
/// 任何情况都不静默返回 null。
Object? hostConvert(Map<dynamic, dynamic> message) {
  final func = message['func'] as String?;
  final args = (message['args'] as List?) ?? const [];
  switch (func) {
    case 'encodeUtf8':
      return Uint8List.fromList(utf8.encode(_stringArg(args, func, 0)));
    case 'decodeUtf8':
      return _decodeUtf8(jsBytes(_arg(args, func, 0)));
    case 'encodeBase64':
      _checkArgCount(args, func, 1);
      return base64Encode(_bytesArg(args[0]));
    case 'decodeBase64':
      _checkArgCount(args, func, 1);
      try {
        return base64Decode('${args[0]}');
      } on FormatException catch (error) {
        throw ArgumentError('decodeBase64 输入不是合法 base64：$error');
      }
    case 'hexEncode':
      return toHex(jsBytes(_arg(args, func, 0)));
    case 'md5':
      _checkArgCount(args, func, 1);
      return Uint8List.fromList(md5.convert(_bytesArg(args[0])).bytes);
    case 'sha1':
      _checkArgCount(args, func, 1);
      return Uint8List.fromList(sha1.convert(_bytesArg(args[0])).bytes);
    case 'sha256':
      _checkArgCount(args, func, 1);
      return Uint8List.fromList(sha256.convert(_bytesArg(args[0])).bytes);
    case 'sha512':
      _checkArgCount(args, func, 1);
      return Uint8List.fromList(sha512.convert(_bytesArg(args[0])).bytes);
    case 'hmac':
      return Uint8List.fromList(_hmacDigest(args, func).bytes);
    case 'hmacString':
      return toHex(_hmacDigest(args, func).bytes);
    case 'decryptAesEcb':
      return _decryptAes(args, func, 'ecb');
    case 'decryptAesCbc':
      return _decryptAes(args, func, 'cbc');
    case 'decryptAesCfb':
      return _decryptAes(args, func, 'cfb');
    case 'decryptAesOfb':
      return _decryptAes(args, func, 'ofb');
    case 'decryptRsa':
      return _decryptRsa(args, func);
    default:
      throw UnsupportedError('未实现的 Convert 函数：$func');
  }
}

/// 把 JS 侧传来的任意字节表示统一成 [Uint8List]。
///
/// 支持 `Uint8List` / `List<int>` / `List<dynamic>`；其它类型或越界字节
/// 抛 [ArgumentError]，避免后续加密流程拿到被截断的数据。
Uint8List jsBytes(Object? v) {
  if (v is Uint8List) return v;
  if (v is! List) {
    throw ArgumentError.value(v, 'v', '需要字节数组，实际是 ${v.runtimeType}');
  }
  final bytes = Uint8List(v.length);
  for (var i = 0; i < v.length; i++) {
    final value = jsInt(v[i], -1);
    if (value < 0 || value > 255) {
      throw ArgumentError.value(v[i], 'v[$i]', '字节必须是 0..255 的整数');
    }
    bytes[i] = value;
  }
  return bytes;
}

/// 把 JS 侧传来的任意整数宽容解析；null 用 [fallback]，其余非法值抛错。
///
/// 数字字符串与 double 都会转成 int，方便 JS 侧把 `3.0` 或 `"3"` 直接传过来。
int jsInt(Object? v, [int fallback = 0]) {
  if (v == null) return fallback;
  final num? parsed = switch (v) {
    num n => n,
    String s => num.tryParse(s.trim()),
    _ => null,
  };
  // NaN / Infinity 不能 toInt，否则会抛 UnsupportedError 而不是 ArgumentError。
  if (parsed == null || !parsed.isFinite) {
    throw ArgumentError.value(v, 'v', '需要整数，实际是 ${v.runtimeType}');
  }
  return parsed.toInt();
}

/// 字节转小写 hex 字符串（每字节固定两位）。
String toHex(List<int> bytes) {
  final buffer = StringBuffer();
  for (final byte in bytes) {
    buffer.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// 取第 [index] 个参数，缺参时统一抛 [ArgumentError] 并带上函数名。
Object? _arg(List<dynamic> args, String? func, int index) {
  if (index >= args.length) {
    throw ArgumentError('$func 缺少第 $index 个参数');
  }
  return args[index];
}

/// 取字符串参数；类型不符时抛 [ArgumentError]。
String _stringArg(List<dynamic> args, String? func, int index) {
  final value = _arg(args, func, index);
  if (value is String) return value;
  throw ArgumentError.value(value, 'args[$index]', '$func 需要字符串参数');
}

/// 校验参数个数必须恰为 [count]；多传或少传都抛 [ArgumentError]。
void _checkArgCount(List<dynamic> args, String? func, int count) {
  if (args.length != count) {
    throw ArgumentError('$func 需要 $count 个参数，实际收到 ${args.length} 个');
  }
}

/// 取字节参数：接受 [Uint8List] / `List<int>` / [String]（按 UTF-8 编码）。
///
/// JS API 文档规定哈希与 base64 的输入是 ArrayBuffer，但历史源可能直接传字符串，
/// 这里统一宽容处理，调用方不必分别判断。
///
/// 除哈希/base64 外，HMAC 的 key 与 value 也走这里（见 [_hmacDigest]）：函数名带
/// `String` 不代表参数是文本，`picacg` / `copy_manga` 传的就是字节。
Uint8List _bytesArg(Object? value) {
  if (value is String) return Uint8List.fromList(utf8.encode(value));
  return jsBytes(value);
}

/// 计算 HMAC：参数依次为 key、value、hash 名，返回原始摘要。
///
/// key 与 value **必须宽容字节**，不能按函数名当 String：真实源传的就是字节。
/// `picacg.js:19-21` 是 `hmacString(encodeUtf8(key), encodeUtf8(data), 'sha256')`、
/// `copy_manga.js:47-51` 是 `hmacString(decodeBase64(secret), encodeUtf8(ts), ...)`，
/// 两者在 flutter_qjs 里都落地成 `Uint8List`（wrapper.dart:169 的 ArrayBuffer 分支）。
/// 早期这里用 `_stringArg` 硬取字符串，于是这两个源的**登录**一进签名就抛
/// 「hmacString 需要字符串参数: _Uint8List」——用户真机实测即此栈。
/// 只改这一处即可兼容两种形态：String 按 UTF-8 取字节（等价于源自己先
/// `encodeUtf8` 再传），字节数组原样使用（内容与原先「强制字符串再逐字重编码」
/// 完全一致）。
///
/// hash 名保持严格字符串：它是**闭集枚举**而不是数据，写成字节只会是源写错。
/// 个数也不放宽——真实调用全是恰好 3 个，放宽只会把「源少写了 hash 名」变成
/// 猜一个默认算法，反而更难查。
///
/// `hmac` 与 `hmacString` 共用本函数：两者输入形态相同，只在 [hostConvert] 里
/// 区分返回值——`hmac` 回原始摘要字节、`hmacString` 回 hex 串。
/// 未知 hash 名抛 [ArgumentError]，避免源拿到错误签名却继续发请求。
Digest _hmacDigest(List<dynamic> args, String? func) {
  _checkArgCount(args, func, 3);
  final key = _bytesArg(_arg(args, func, 0));
  final value = _bytesArg(_arg(args, func, 1));
  final name = _stringArg(args, func, 2);
  final hash = switch (name) {
    'md5' => md5,
    'sha1' => sha1,
    'sha256' => sha256,
    'sha512' => sha512,
    _ => throw ArgumentError.value(name, 'hash', '仅支持 md5/sha1/sha256/sha512'),
  };
  return Hmac(hash, key).convert(value);
}

/// 解码 UTF-8 字节；非法序列转成 [ArgumentError] 而不是泄露 [FormatException]。
String _decodeUtf8(Uint8List bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException catch (error) {
    throw ArgumentError('字节不是合法的 UTF-8：${error.message}');
  }
}

/// AES 解密统一入口：[mode] 取 ecb/cbc/cfb/ofb。doc 形态是 ecb 传
/// `(value, key)`、cbc/cfb/ofb 传 `(value, key, iv)`；ecb/cbc 多出的第 3/4 个参数
/// 是本项目早期的可选 padding（默认 'pkcs7'，可传 'none'），cfb/ofb 是流模式，
/// 一律不去填充。
Uint8List _decryptAes(List<dynamic> args, String? func, String mode) {
  final hasIv = mode != 'ecb';
  final hasPadding = mode == 'ecb' || mode == 'cbc';
  final min = hasIv ? 3 : 2;
  final max = hasPadding ? min + 1 : min;
  if (args.length < min) {
    throw ArgumentError('$func 需要 ${hasIv ? 'value、key 与 iv' : 'value 与 key'}');
  }
  if (args.length > max) {
    throw ArgumentError('$func 最多接受 $max 个参数，实际收到 ${args.length} 个');
  }
  final data = jsBytes(_arg(args, func, 0));
  final key = _aesBytes(_arg(args, func, 1), 'key', const [16, 24, 32]);
  final iv = hasIv ? _aesBytes(_arg(args, func, 2), 'iv', const [16]) : null;
  final cipher = switch (mode) {
    'ecb' => ECBBlockCipher(AESEngine()),
    'cbc' => CBCBlockCipher(AESEngine()),
    'cfb' => CFBBlockCipher(AESEngine(), 16),
    _ => OFBBlockCipher(AESEngine(), 16),
  };
  final params = iv == null
      ? KeyParameter(key)
      : ParametersWithIV<KeyParameter>(KeyParameter(key), iv);
  if (!hasPadding || !_usePkcs7(args, func, hasIv ? 3 : 2)) {
    cipher.init(false, params);
    return _processBlocks(cipher, data);
  }
  if (data.isEmpty || data.length % 16 != 0) {
    throw ArgumentError('$func 密文长度必须是 16 的非零整数倍');
  }
  cipher.init(false, params);
  final plain = _processBlocks(cipher, data);
  // doc 形态不传 padding：填充合法就剥离，结尾不像填充时按裸块原样返回，既兼容
  // 无填充密文，也避免源传裸块时因「填充非法」直接失败。
  final pad = plain.isEmpty ? 0 : plain.last;
  if (pad < 1 || pad > 16 || pad > plain.length) return plain;
  final padded = plain.skip(plain.length - pad).every((b) => b == pad);
  return padded ? Uint8List.sublistView(plain, 0, plain.length - pad) : plain;
}

/// 校验并返回 AES 的 key/iv 字节数组；长度非法时抛 [ArgumentError]。
Uint8List _aesBytes(Object? value, String name, List<int> allowed) {
  final bytes = jsBytes(value);
  if (!allowed.contains(bytes.length)) {
    throw ArgumentError('$name 长度必须是 $allowed，实际是 ${bytes.length}');
  }
  return bytes;
}

/// 读取可选 padding 参数：缺省/null/'pkcs7' 表示按 PKCS7 去填充（结尾不合法时
/// 由调用方按裸块原样返回），'none' 表示原样。
bool _usePkcs7(List<dynamic> args, String? func, int index) {
  if (index >= args.length || args[index] == null) return true;
  return switch (args[index]) {
    'pkcs7' => true,
    'none' => false,
    _ => throw ArgumentError('$func 仅支持 pkcs7/none'),
  };
}

/// 按 [BlockCipher.blockSize] 逐块解密；[stream] 为 true 时末块可不足一块。
Uint8List _processBlocks(BlockCipher cipher, Uint8List data) {
  final blockSize = cipher.blockSize;
  final stream = cipher is CFBBlockCipher || cipher is OFBBlockCipher;
  if (!stream && data.length % blockSize != 0) {
    throw ArgumentError('密文长度必须是 $blockSize 字节的整数倍');
  }
  final out = Uint8List(data.length);
  final block = Uint8List(blockSize);
  for (var offset = 0; offset < data.length; offset += blockSize) {
    final end =
        offset + blockSize <= data.length ? offset + blockSize : data.length;
    if (end - offset == blockSize) {
      cipher.processBlock(data, offset, out, offset);
      continue;
    }
    block.fillRange(0, blockSize, 0);
    block.setRange(0, end - offset, data, offset);
    final tail = Uint8List(blockSize);
    cipher.processBlock(block, 0, tail, 0);
    out.setRange(offset, end, tail);
  }
  return out;
}

/// 用 RSA 公钥解密 [data]，并剥离 PKCS#1 v1.5 的 `00 02 ... 00` 填充。
Uint8List _decryptRsa(List<dynamic> args, String? func) {
  _checkArgCount(args, func, 2);
  final key = _parseRsaPublicKey(_rsaKeyBytes(args[1]));
  final keySize = (key.modulus!.bitLength + 7) ~/ 8;
  final data = jsBytes(_arg(args, func, 0));
  if (data.isEmpty || data.length > keySize) {
    throw ArgumentError('RSA 密文长度必须在 1..$keySize 之间');
  }
  var plain = (RSAEngine()..init(false, PublicKeyParameter<RSAPublicKey>(key)))
      .process(data);
  if (plain.length < keySize) {
    plain = Uint8List(keySize)
      ..setRange(keySize - plain.length, keySize, plain);
  }
  if (plain.length < 11 || plain[0] != 0 || plain[1] != 2) {
    throw ArgumentError('RSA 解密结果不是合法的 PKCS#1 v1.5 填充');
  }
  final separator = plain.indexOf(0, 2);
  if (separator < 10) {
    throw ArgumentError('RSA 解密结果缺少 PKCS#1 v1.5 分隔符');
  }
  return Uint8List.fromList(plain.sublist(separator + 1));
}

/// 取 RSA 公钥的 DER 字节：doc 规定 key 是 ArrayBuffer(DER)，早期 init.js 也传过
/// PEM 文本（含它的字节形式），剥掉头尾后按 base64 解出 DER。
Uint8List _rsaKeyBytes(Object? value) {
  final bytes =
      value is String ? Uint8List.fromList(utf8.encode(value)) : jsBytes(value);
  if (value is! String &&
      (bytes.length < 11 || bytes[0] != 0x2d || bytes[1] != 0x2d)) {
    return bytes;
  }
  final body = utf8
      .decode(bytes, allowMalformed: true)
      .replaceAll(RegExp(r'-----[^-]+-----'), '')
      .replaceAll(RegExp(r'\s+'), '');
  if (body.isEmpty) throw ArgumentError('RSA 公钥为空');
  return base64.decode(body); // 非 base64 的 FormatException 由解析入口兜成 ArgumentError
}

/// 解析 RSA 公钥 DER：裸 PKCS#1 与 SPKI（BIT STRING 包裹 PKCS#1）都支持。
RSAPublicKey _parseRsaPublicKey(Uint8List der) {
  try {
    final top = ASN1Parser(der).nextObject();
    final elements = top is ASN1Sequence ? top.elements : null;
    if (elements == null || elements.isEmpty) {
      throw ArgumentError('RSA 公钥 DER 不是 SEQUENCE');
    }
    final key = elements.length == 2 && elements[0] is ASN1Integer
        ? top as ASN1Sequence
        : _spkiInnerKey(elements);
    final modulus = (key.elements![0] as ASN1Integer).integer!;
    final exponent = (key.elements![1] as ASN1Integer).integer!;
    if (modulus <= BigInt.zero || exponent <= BigInt.zero) {
      throw ArgumentError('RSA 公钥的 modulus/exponent 必须为正数');
    }
    return RSAPublicKey(modulus, exponent);
  } on ArgumentError {
    rethrow;
  } catch (error) {
    throw ArgumentError('RSA 公钥非法：$error');
  }
}

/// 从 SPKI 的 subjectPublicKey BIT STRING 里取出 PKCS#1 的 RSA 公钥序列。
ASN1Sequence _spkiInnerKey(List<ASN1Object> elements) {
  final bits = elements.length == 2 && elements[1] is ASN1BitString
      ? (elements[1] as ASN1BitString).stringValues
      : null;
  if (bits == null) throw ArgumentError('RSA 公钥 DER 结构无法识别');
  final inner = ASN1Parser(Uint8List.fromList(bits)).nextObject();
  final keys = inner is ASN1Sequence ? inner.elements : null;
  if (keys == null || keys.length != 2) {
    throw ArgumentError('RSA 公钥 DER 结构无法识别');
  }
  return inner as ASN1Sequence;
}
