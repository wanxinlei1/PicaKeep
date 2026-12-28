import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/network/jm_network/jm_headers.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';

/// 30 计划 P0-1：JM API 域名默认清单的单一来源。
///
/// 锁三件事：常量内容 = 2026-11-29 实测官方清单；`base.dart` 位置寻址的
/// settings[85] 默认值直接引用同一常量；旧内置清单仍保留（供「首次使用」判定）。

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const official = [
    'www.cdnbtd.cc',
    'www.cdnutc.cc',
    'www.cdngwc.net',
    'www.cdngwc.club',
  ];

  test('默认清单等于当前官方清单，且每项都是合法主机名', () {
    final defaults = kDefaultJmApiDomains.split(',');
    expect(defaults, official);
    expect(defaults.toSet().length, defaults.length, reason: '不允许重复项');
    final hostPattern = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z]{2,}$');
    for (final domain in defaults) {
      expect(hostPattern.hasMatch(domain), isTrue, reason: domain);
    }
  });

  test('base.dart 的 settings[85] 默认值引用同一常量，其他槽位索引不变', () {
    final defaults = Appdata().settings;
    expect(defaults.length, 227, reason: 'settings 是位置寻址数组，长度不得漂移');
    expect(defaults[85], kDefaultJmApiDomains,
        reason: '默认值必须与 _domains fallback 同一来源，否则又会各自漂移');
    expect(defaults[85].split(','), official);
    // 仅确认相邻槽位与版本槽未被动过，防止改 85 时手滑。
    expect(defaults[86], 'https://cdn-msp.jmapiproxy3.cc');
    expect(defaults[89], '2.0.11');
    expect(defaults[17], '0', reason: 'settings[17] 是 API 分流索引，默认仍为 0');
  });

  test('旧内置清单单独保留且不等于新清单（供首次使用判定，不再作为可用地址）', () {
    expect(kLegacyJmApiDomains.split(','), [
      'www.cdntwice.org',
      'www.cdnsha.org',
      'www.cdnaspa.cc',
      'www.cdnntr.cc',
    ]);
    expect(kDefaultJmApiDomains, isNot(kLegacyJmApiDomains));
  });

  test('首次使用判定只认空清单与旧内置清单', () {
    final network = JmNetwork();
    appdata.settings = Appdata().settings;

    appdata.settings[85] = '';
    expect(network.needsInitialDomainRefreshForTesting, isTrue);

    appdata.settings[85] = kLegacyJmApiDomains;
    expect(network.needsInitialDomainRefreshForTesting, isTrue);

    appdata.settings[85] = kDefaultJmApiDomains;
    expect(network.needsInitialDomainRefreshForTesting, isFalse,
        reason: '新装用户拿到的是新内置清单，清单本身失效时走探测失败回退');

    appdata.settings[85] = 'custom1.example.test,custom2.example.test';
    expect(network.needsInitialDomainRefreshForTesting, isFalse,
        reason: '非内置值可能是用户手填，启动预热不得自动覆盖');
  });
}