import 'package:picakeep/foundation/app_update_version.dart';
import 'package:test/test.dart';

void main() {
  void expectOlder(
    String older,
    String newer, {
    String olderBuild = '',
    String newerBuild = '',
  }) {
    final left = AppUpdateVersion.parse(older, buildNumber: olderBuild);
    final right = AppUpdateVersion.parse(newer, buildNumber: newerBuild);
    expect(left.compareTo(right), lessThan(0));
    expect(right.compareTo(left), greaterThan(0));
  }

  group('AppUpdateVersion.parse', () {
    test('preserves the version and separately supplied build number', () {
      final parsed = AppUpdateVersion.parse(
        'V1.9.100-rc.2+build.001',
        buildNumber: '00042',
      );
      expect(parsed.version, 'V1.9.100-rc.2+build.001');
      expect(parsed.buildNumber, '00042');
      expect(AppUpdateVersion.parse('0.0.0').buildNumber, isEmpty);
    });

    test('accepts one optional lowercase or uppercase version prefix', () {
      final plain = AppUpdateVersion.parse('1.2.3');
      expect(AppUpdateVersion.parse('v1.2.3').compareTo(plain), 0);
      expect(AppUpdateVersion.parse('V1.2.3').compareTo(plain), 0);
    });

    test('accepts SemVer ASCII identifiers and leading zeroes in metadata', () {
      for (final version in [
        '0.0.0',
        '1.2.3-alpha-beta.123abc.-',
        '1.2.3-0',
        '1.2.3+001.002',
        '1.2.3-alpha+sha-ABC.0001',
      ]) {
        expect(AppUpdateVersion.parse(version).version, version);
      }
    });

    const invalidVersions = [
      '',
      ' ',
      'v',
      'V',
      '1',
      '1.2',
      '1.2.3.4',
      '01.2.3',
      '1.02.3',
      '1.2.03',
      '-1.2.3',
      '+1.2.3',
      'vv1.2.3',
      'vV1.2.3',
      ' 1.2.3',
      '1.2.3 ',
      '1.2.3\n',
      '1.2.3\r\n',
      '1.2.3-',
      '1.2.3-alpha.',
      '1.2.3-.alpha',
      '1.2.3-alpha..1',
      '1.2.3-01',
      '1.2.3-alpha.01',
      '1.2.3-alpha_1',
      '1.2.3-预览',
      '1.2.3+',
      '1.2.3+build.',
      '1.2.3+.build',
      '1.2.3+build..1',
      '1.2.3+build_1',
      '1.2.3+build+1',
      '１.2.3',
    ];
    for (var index = 0; index < invalidVersions.length; index++) {
      test('rejects invalid version case $index rather than assuming zero', () {
        expect(
          () => AppUpdateVersion.parse(invalidVersions[index]),
          throwsFormatException,
        );
      });
    }
  });

  group('SemVer precedence', () {
    test('compares major, minor and patch components numerically', () {
      expectOlder('1.9.99', '1.9.100');
      expectOlder('1.9.999', '1.10.0');
      expectOlder('1.999.999', '2.0.0');
      expectOlder('9.0.0', '10.0.0');
    });

    test('follows the SemVer specification prerelease ordering example', () {
      const ordered = [
        '1.0.0-alpha',
        '1.0.0-alpha.1',
        '1.0.0-alpha.beta',
        '1.0.0-beta',
        '1.0.0-beta.2',
        '1.0.0-beta.11',
        '1.0.0-rc.1',
        '1.0.0',
      ];
      for (var left = 0; left < ordered.length; left++) {
        for (var right = left + 1; right < ordered.length; right++) {
          expectOlder(ordered[left], ordered[right]);
        }
      }
    });

    test('compares numeric prerelease segments and identifier types', () {
      expectOlder('1.2.3-rc.9', '1.2.3-rc.10');
      expectOlder('1.2.3-123', '1.2.3-alpha');
      expectOlder('1.2.3-alpha', '1.2.3-alpha.0');
      expectOlder('1.2.3-ALPHA', '1.2.3-alpha');
      // Nonnumeric identifiers are ASCII strings, not natural-sort tokens.
      expectOlder('1.2.3-alpha10', '1.2.3-alpha2');
    });

    test('a release follows its own prereleases, not all prereleases', () {
      expectOlder('1.2.3-rc.99', '1.2.3');
      expectOlder('1.2.3', '1.2.4-alpha');
    });

    test('numeric comparisons do not overflow or lose precision', () {
      expectOlder(
        '999999999999999999999999999999.0.0',
        '1000000000000000000000000000000.0.0',
      );
      expectOlder('1.2.9007199254740992', '1.2.9007199254740993');
      expectOlder('1.2.3-rc.9007199254740992', '1.2.3-rc.9007199254740993');
    });

    test('metadata never affects SemVer ordering or becomes a build number',
        () {
      final plain = AppUpdateVersion.parse('1.2.3');
      for (final version in ['1.2.3+1', '1.2.3+9999', 'v1.2.3+sha.ABC']) {
        final metadataVersion = AppUpdateVersion.parse(version);
        expect(metadataVersion.compareTo(plain), 0);
        expect(plain.compareTo(metadataVersion), 0);
        expect(metadataVersion.buildNumber, isEmpty);
      }
      expectOlder('1.2.3-alpha+999', '1.2.3+1');
    });

    test('the same version compares equal to itself', () {
      final version =
          AppUpdateVersion.parse('v1.2.3-rc.2+sha', buildNumber: '4');
      expect(version.compareTo(version), 0);
    });
  });

  group('installation build number tie-breaker', () {
    test('compares numeric builds only for matching SemVer precedence', () {
      expectOlder('1.9.100', '1.9.100', olderBuild: '9', newerBuild: '10');
      expectOlder('1.2.3-rc.2', '1.2.3-rc.2', olderBuild: '1', newerBuild: '2');
      expectOlder('v1.2.3+999', 'V1.2.3+1', olderBuild: '4', newerBuild: '5');
      expectOlder('1.2.3', '1.2.3', olderBuild: '0', newerBuild: '1');
    });

    test('accepts leading zeroes and compares builds without precision loss',
        () {
      final left = AppUpdateVersion.parse('1.2.3', buildNumber: '00042');
      final right = AppUpdateVersion.parse('1.2.3', buildNumber: '42');
      expect(left.compareTo(right), 0);
      expect(right.compareTo(left), 0);
      expect(
        AppUpdateVersion.parse('1.2.3', buildNumber: '000').compareTo(
          AppUpdateVersion.parse('1.2.3', buildNumber: '0'),
        ),
        0,
      );
      expectOlder(
        '1.2.3',
        '1.2.3',
        olderBuild: '9007199254740992',
        newerBuild: '9007199254740993',
      );
    });

    test('does not compare builds if either is missing or not ASCII digits',
        () {
      for (final build in [
        '',
        '-1',
        '+1',
        '1.0',
        '1e3',
        'abc',
        ' 1',
        '1 ',
        '1\n',
        '１２'
      ]) {
        final unavailable = AppUpdateVersion.parse('1.2.3', buildNumber: build);
        final numeric = AppUpdateVersion.parse('1.2.3', buildNumber: '42');
        expect(unavailable.buildNumber, build);
        expect(unavailable.compareTo(numeric), 0, reason: 'build: $build');
        expect(numeric.compareTo(unavailable), 0, reason: 'build: $build');
      }
      expect(
        AppUpdateVersion.parse('1.2.3', buildNumber: 'abc').compareTo(
          AppUpdateVersion.parse('1.2.3', buildNumber: '-1'),
        ),
        0,
      );
    });

    test('a large build cannot make older SemVer or a prerelease newer', () {
      expectOlder('1.9.99', '1.9.100', olderBuild: '999999', newerBuild: '1');
      expectOlder('1.8.999', '1.9.0', olderBuild: '999999', newerBuild: '1');
      expectOlder('1.999.999', '2.0.0', olderBuild: '999999', newerBuild: '1');
      expectOlder('1.2.3-rc.99', '1.2.3',
          olderBuild: '999999', newerBuild: '1');
      expectOlder('1.2.3-alpha', '1.2.3-beta',
          olderBuild: '999999', newerBuild: '1');
    });
  });
}
