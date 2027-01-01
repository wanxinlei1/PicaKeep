import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只持久化入口和服务地址，不在偏好设置中存放令牌。
class PlazaPreferences extends ChangeNotifier {
  PlazaPreferences._();

  static final instance = PlazaPreferences._();

  @visibleForTesting
  factory PlazaPreferences.forTesting() => PlazaPreferences._();

  static const _visibleKey = 'plaza.tab.visible';
  static const _mergedKey = 'plaza.tab.merged';
  static const _endpointKey = 'plaza.service.url';
  static const _defaultEndpoint = String.fromEnvironment('PICAKEEP_PLAZA_URL');

  bool _visible = false;
  bool _merged = false;
  String _endpoint = '';
  Future<void>? _loading;

  bool get visible => _visible;
  bool get merged => _visible && _merged;
  String get endpoint => _endpoint;

  bool _loaded = false;

  // 只在首次读取期间共享异步操作，后续调用由当前调用者的 Zone 完成。
  Future<void> load() =>
      _loaded ? Future<void>.value() : (_loading ??= _read());

  Future<void> _read() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _visible = prefs.getBool(_visibleKey) ?? false;
      _merged = prefs.getBool(_mergedKey) ?? false;
      _endpoint =
          normalizeEndpoint(prefs.getString(_endpointKey) ?? _defaultEndpoint);
    } catch (_) {
      // 无法读取配置或旧地址非法时保持离线，不尝试连接备用服务器。
      _endpoint = '';
    }
    _loaded = true;
    _loading = null;
    notifyListeners();
  }

  /// 空值启用离线模式，开发环境只允许回环地址使用明文 HTTP。
  static String normalizeEndpoint(String value) {
    final text = value.trim();
    if (text.isEmpty) return '';
    final uri = Uri.tryParse(text);
    const loopback = {'localhost', '127.0.0.1', '::1'};
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        text.contains('@') ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        RegExp(r'[\s\\]').hasMatch(text) ||
        (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) ||
        (uri.scheme != 'https' &&
            !(uri.scheme == 'http' && loopback.contains(uri.host)))) {
      throw const FormatException('请使用 HTTPS 服务地址，不要包含账号、参数或片段');
    }
    return uri.toString().replaceFirst(RegExp(r'/+$'), '');
  }

  Future<void> setVisible(bool value) async {
    await load();
    if (_visible == value) return;
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(_visibleKey, value)) throw StateError('无法保存广场设置');
    _visible = value;
    notifyListeners();
  }

  Future<void> setMerged(bool value) async {
    await load();
    if (!_visible || value == _merged) return;
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(_mergedKey, value)) throw StateError('无法保存合并设置');
    _merged = value;
    notifyListeners();
  }

  Future<void> setEndpoint(String value) async {
    final next = normalizeEndpoint(value);
    await load();
    if (next == _endpoint) return;
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(_endpointKey, next)) {
      throw StateError('无法保存服务地址');
    }
    _endpoint = next;
    notifyListeners();
  }
}
