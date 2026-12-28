/// `eh_torrent_models.dart` 的 gdata 解析夹具测试（计划 80 步骤 1/2）。
///
/// 全程不出网：只把 inline JSON 喂给 `parseGdataTorrents` / `EhTorrentInfo.fromJson`。
///
/// 锁的是三态判据里最容易退化的两件事：
/// 1. **"有种子"必须是真解析出字段**，不能只断言"不抛"；
/// 2. **"结构变了"必须报 parse**，不能伪装成"该画廊没有种子"。
///
/// 夹具形状取自真实 gdata 响应（实测 `torrentcount`/`added`/`tsize`/`fsize` 为
/// 字符串、`gid` 为整数；同一条响应里也可能混整数），此处刻意保留混型。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/network/eh_network/eh_torrent_models.dart';
import 'package:picakeep/network/res.dart';

/// 两条合法种子，字段混型（字符串 + 整数），第二条 name 含中文和空格。
///
/// `torrentcount` 故意写成 `"5"` 而实际只有 2 条：真实站点也存在 count 落后于
/// 列表的情况，本夹具同时锁住"count 只用于判'该不该有种子'，不用于裁剪列表"。
const String _twoTorrents = '''
{"gmetadata":[{"gid":2231376,"torrentcount":"5","torrents":[
  {"hash":"25198ccc3cd88393897aa5c630eb95d5ec4f695e","added":"1634958428","name":"[Gentsuki] A.zip","tsize":"12256","fsize":"310511523"},
  {"hash":"8e335d09dcb6600bb5bc18eb636bc84cb89703a2","added":1645552636,"name":"B 中文 名字.zip","tsize":75407,"fsize":376744038}
]}]}
''';

/// 明确"没有种子"：count=0 且 torrents 为空。
const String _empty = '{"gmetadata":[{"gid":1,"torrentcount":"0","torrents":[]}]}';

/// "容器在、条目也在，但没有一条读得出 hash" ⇒ 结构不符，必须抛。
const String _broken =
    '{"gmetadata":[{"gid":1,"torrentcount":"2","torrents":[{"name":"x"},{"name":"y"}]}]}';

/// 非法 token：gmetadata 条目自带站点原文 error。
const String _invalidToken =
    '{"gmetadata":[{"gid":1,"error":"Key missing, or incorrect key provided."}]}';

/// 顶层 error（例如 method 不支持），没有 gmetadata。
const String _topLevelError = '{"error":"Unsupported method provided"}';

/// 单条坏种子（hash 只有 39 位）+ 一条好种子：坏条目跳过、好条目保留。
const String _oneBadOneGood = '''
{"gmetadata":[{"gid":9,"torrentcount":"2","torrents":[
  {"hash":"25198ccc3cd88393897aa5c630eb95d5ec4f695","name":"坏 hash"},
  {"hash":"25198ccc3cd88393897aa5c630eb95d5ec4f695e","name":"好种子"}
]}]}
''';

/// 大写 hash 必须归一为小写。
const String _upperHash =
    '{"gmetadata":[{"gid":9,"torrentcount":"1","torrents":[{"hash":"25198CCC3CD88393897AA5C630EB95D5EC4F695E","name":"大写"}]}]}';

/// 字段缺失 / 坏值：name 空、added/tsize/fsize 非数字。
const String _sloppyFields = '''
{"gmetadata":[{"gid":9,"torrentcount":"1","torrents":[
  {"hash":"25198ccc3cd88393897aa5c630eb95d5ec4f695e","name":"   ","added":"not-a-number","tsize":null,"fsize":[]}
]}]}
''';

void main() {
  group('parseGdataTorrents 正向', () {
    test('两条合法种子：字段精确、hash 小写、统计字段为 null', () {
      final list = parseGdataTorrents(_twoTorrents);
      expect(list, hasLength(2));

      expect(list[0].hash, '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
      expect(list[0].name, '[Gentsuki] A.zip');
      expect(list[0].added, 1634958428);
      expect(list[0].torrentBytes, 12256);
      expect(list[0].contentBytes, 310511523);

      // 中文 + 空格原样保留（不能被 trim/encode 弄坏）。
      expect(list[1].hash, '8e335d09dcb6600bb5bc18eb636bc84cb89703a2');
      expect(list[1].name, 'B 中文 名字.zip');
      expect(list[1].added, 1645552636);
      expect(list[1].torrentBytes, 75407);
      expect(list[1].contentBytes, 376744038);

      // P1 未富化时必须是 null，禁止用 0 冒充。
      for (final t in list) {
        expect(t.seeds, isNull);
        expect(t.leechers, isNull);
        expect(t.completes, isNull);
      }
    });

    test('torrentcount=0 ⇒ 空列表且不抛（"没有种子"是正常结果）', () {
      expect(parseGdataTorrents(_empty), isEmpty);
    });

    test('count=0 但列表里有合法条目 ⇒ 以实际条目为准（字段漂移兜底）', () {
      const body = '{"gmetadata":[{"gid":9,"torrentcount":"0","torrents":['
          '{"hash":"25198ccc3cd88393897aa5c630eb95d5ec4f695e","name":"仍有"}]}]}';
      final list = parseGdataTorrents(body);
      expect(list, hasLength(1));
      expect(list.single.name, '仍有');
    });

    test('hash 大写归一为小写', () {
      final list = parseGdataTorrents(_upperHash);
      expect(list.single.hash, '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
    });

    test('name 全空白 ⇒ "(未命名)"；坏数值字段 ⇒ 0', () {
      final list = parseGdataTorrents(_sloppyFields);
      expect(list, hasLength(1));
      expect(list.single.name, '(未命名)');
      expect(list.single.added, 0);
      expect(list.single.torrentBytes, 0);
      expect(list.single.contentBytes, 0);
    });

    test('expectedGid 与响应一致 ⇒ 正常返回', () {
      final list = parseGdataTorrents(_twoTorrents, expectedGid: '2231376');
      expect(list, hasLength(2));
    });

    test('单条坏种子跳过，同画廊好种子仍返回（skipped 不升级为错误）', () {
      final list = parseGdataTorrents(_oneBadOneGood);
      expect(list, hasLength(1));
      expect(list.single.name, '好种子');
    });

    test('EhTorrentInfo.fromJson 可直接构造合法条目', () {
      final info = EhTorrentInfo.fromJson(const {
        'hash': '25198ccc3cd88393897aa5c630eb95d5ec4f695e',
        'name': ' 名字 ',
        'added': '1634958428',
        'tsize': 12256,
        'fsize': '310511523',
      });
      expect(info.hash, '25198ccc3cd88393897aa5c630eb95d5ec4f695e');
      expect(info.name, '名字');
      expect(info.added, 1634958428);
      expect(info.torrentBytes, 12256);
      expect(info.contentBytes, 310511523);
    });

    test('copyWith 可把 P1 统计字段填上，原对象不变', () {
      final info = parseGdataTorrents(_twoTorrents).first;
      final enriched = info.copyWith(seeds: 3, leechers: 1, completes: 7);
      expect(enriched.seeds, 3);
      expect(enriched.leechers, 1);
      expect(enriched.completes, 7);
      expect(enriched.hash, info.hash);
      expect(info.seeds, isNull, reason: 'copyWith 不能改原对象');
    });
  });

  group('parseGdataTorrents 反向', () {
    test('结构不符（count>0 却 0 条合法种子）⇒ parse', () {
      expect(
        () => parseGdataTorrents(_broken),
        throwsA(
          isA<EhTorrentParseException>()
              .having((e) => e.errorCode, 'errorCode', ResErrorCode.parse)
              .having((e) => e.message, 'message', contains('count=2')),
        ),
      );
    });

    test('非 JSON ⇒ parse', () {
      expect(
        () => parseGdataTorrents('<html>not json</html>'),
        throwsA(isA<EhTorrentParseException>()
            .having((e) => e.errorCode, 'errorCode', ResErrorCode.parse)),
      );
    });

    test('gmetadata 为空数组 ⇒ parse', () {
      expect(
        () => parseGdataTorrents('{"gmetadata":[]}'),
        throwsA(isA<EhTorrentParseException>()
            .having((e) => e.errorCode, 'errorCode', ResErrorCode.parse)),
      );
    });

    test('没有 gmetadata（顶层 error）⇒ parse，message 保留站点原文', () {
      expect(
        () => parseGdataTorrents(_topLevelError),
        throwsA(
          isA<EhTorrentParseException>()
              .having((e) => e.errorCode, 'errorCode', ResErrorCode.parse)
              .having((e) => e.message, 'message',
                  contains('Unsupported method provided')),
        ),
      );
    });

    test('gdata 条目带 error（非法 token）⇒ invalidArgument，保留站点原文', () {
      expect(
        () => parseGdataTorrents(_invalidToken),
        throwsA(
          isA<EhTorrentParseException>()
              .having((e) => e.errorCode, 'errorCode', ResErrorCode.invalidArgument)
              .having((e) => e.message, 'message',
                  contains('Key missing, or incorrect key provided.')),
        ),
      );
    });

    test('expectedGid 与响应不一致 ⇒ parse（响应与请求不匹配）', () {
      expect(
        () => parseGdataTorrents(_twoTorrents, expectedGid: '9999999'),
        throwsA(
          isA<EhTorrentParseException>()
              .having((e) => e.errorCode, 'errorCode', ResErrorCode.parse)
              .having((e) => e.message, 'message', contains('不匹配')),
        ),
      );
    });

    test('全部条目 hash 非法 ⇒ parse（不是空列表）', () {
      expect(
        () => parseGdataTorrents(
            '{"gmetadata":[{"gid":1,"torrentcount":"2","torrents":[{"hash":"abc"},{"hash":""}]}]}'),
        throwsA(
          isA<EhTorrentParseException>()
              .having((e) => e.errorCode, 'errorCode', ResErrorCode.parse)
              .having((e) => e.message, 'message', contains('跳过 2 条')),
        ),
      );
    });

    test('EhTorrentInfo.fromJson 坏 hash ⇒ parse', () {
      expect(
        () => EhTorrentInfo.fromJson(const {'hash': 'xyz', 'name': 'n'}),
        throwsA(isA<EhTorrentParseException>()
            .having((e) => e.errorCode, 'errorCode', ResErrorCode.parse)),
      );
    });

    test('顶层不是 JSON 对象（数组）⇒ parse', () {
      expect(
        () => parseGdataTorrents('[1,2,3]'),
        throwsA(isA<EhTorrentParseException>()
            .having((e) => e.errorCode, 'errorCode', ResErrorCode.parse)),
      );
    });

    test('异常默认 errorCode 是 parse', () {
      final e = EhTorrentParseException('x');
      expect(e.errorCode, ResErrorCode.parse);
      expect(e.toString(), contains('parse'));
    });
  });
}
