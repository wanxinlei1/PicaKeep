import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/share_plaza/plaza_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('128：默认隐藏、合并依赖显示开关，设置可从偏好中还原', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = PlazaPreferences.forTesting();
    addTearDown(prefs.dispose);
    await prefs.load();
    expect(prefs.visible, isFalse);
    expect(prefs.merged, isFalse);
    await prefs.setMerged(true);
    await prefs.setVisible(true);
    expect(prefs.merged, isFalse);
    await prefs.setMerged(true);
    await prefs.setEndpoint('https://example.org/test/');
    final restored = PlazaPreferences.forTesting();
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.visible, isTrue);
    expect(restored.merged, isTrue);
    expect(restored.endpoint, 'https://example.org/test');
    await restored.setVisible(false);
    expect(restored.merged, isFalse);
    await restored.setEndpoint('');
    expect(restored.endpoint, isEmpty);
  });

  test('128：拒绝非回环 HTTP、凭据、参数和片段，允许空地址离线', () {
    const normalize = PlazaPreferences.normalizeEndpoint;
    for (final value in [
      'http://example.org',
      'http://localhost.evil.test',
      'https://user:pass@example.org',
      'https://@example.org',
      'https://example.org?q=abc',
      'https://example.org/#fragment',
      'file:///folder',
      'javascript:foo',
      'https://not a host',
    ]) {
      expect(() => normalize(value), throwsFormatException, reason: value);
    }
    expect(normalize('   '), '');
    expect(normalize('http://localhost:8787/'), 'http://localhost:8787');
    expect(normalize('http://127.0.0.1:8787/'), 'http://127.0.0.1:8787');
  });
}
