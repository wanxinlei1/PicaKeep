import 'dart:convert';

import 'declarative_identity.dart';
import 'favorite_source_id.dart';
import '../network/eh_network/get_gallery_id.dart';

/// 封面所属的作品身份；路径、账号、封面版本由调用方另行管理。
///
/// 在线身份必须有明确来源。不能通过文件名或裸数字推测来源，也不能用
/// `current_download` 等存储来源代替站点或源实例。
final class CoverIdentity {
  const CoverIdentity._(
    this.sourceKey,
    this.workId,
    this.installationId,
    this.isLocal,
  );

  final String sourceKey;
  final String workId;
  final String? installationId;
  final bool isLocal;

  /// 本地作品使用索引持久保存的 UUID；移动作品时保留 UUID 并重绑定路径。
  factory CoverIdentity.local(String uuid) {
    final id = uuid.trim().toLowerCase();
    if (!RegExp(r'^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$')
        .hasMatch(id)) {
      throw ArgumentError.value(uuid, 'uuid', '本地作品需要持久 UUID');
    }
    return CoverIdentity._('local', id, null, true);
  }

  /// 兼容在线、下载与声明式引用的已知 ID 形态；证据不足时返回 null。
  ///
  /// 声明式源传入 [installationId] 或 `declarative:实例:作品` 引用。
  /// 二者同时提供时必须相符，不能把旧安装实例的作品并入新实例。
  static CoverIdentity? fromSource(
    String sourceKey,
    String rawId, {
    String? installationId,
  }) {
    final source = _normalizeSource(sourceKey.trim());
    if (!_isPlainId(source) ||
        const {
          'local',
          'other',
          'favorite',
          'local_album',
          'current_download',
          'original_download',
        }.contains(source.toLowerCase())) {
      return null;
    }
    var id = rawId.trim();
    var instance = installationId?.trim();
    if (instance != null && !_isPlainId(instance)) return null;
    final declared = parseDeclarativeReference(id);
    if (id.startsWith('declarative:')) {
      if (declared == null ||
          !_isPlainId(declared.installationId) ||
          (instance != null && instance != declared.installationId)) {
        return null;
      }
      instance = declared.installationId;
      id = declared.comicId;
    }
    // 安装实例内的 ID 属于源定义，不能套用内置站点的前缀规则。
    if (instance != null) {
      return _isPlainId(id)
          ? CoverIdentity._(source, id, instance, false)
          : null;
    }

    final String? normalized;
    switch (source) {
      case 'jm':
        normalized = extractJmNumericId(
            id.replaceFirst(RegExp(r'^jm', caseSensitive: false), 'jm'));
      case 'nhentai':
        normalized = extractNhentaiNumericId(id.replaceFirst(
            RegExp(r'^nhentai', caseSensitive: false), 'nhentai'));
      case 'pixiv':
        normalized = _pixivId(id);
      case 'ehentai':
        normalized = _ehId(id);
      case 'komiic':
        normalized = _numericId(id, r'^(?:komiic-?)?(\d+)$');
      case 'hitomi':
        normalized = _numericId(id, r'^(?:hitomi)?(\d+)$');
      case 'htmanga':
        normalized = _numericId(id, r'^(?:ht)?(\d+)$');
      case 'copy_manga':
        normalized = _isPlainId(id)
            ? id.replaceFirst(RegExp(r'^copy_manga-'), '')
            : null;
      default:
        normalized = _isPlainId(id) ? id : null;
    }
    if (normalized == null || normalized.isEmpty) return null;
    return CoverIdentity._(source, normalized, null, false);
  }

  /// JSON 数组编码避免来源、实例与作品 ID 含分隔符时碰撞。
  String get key => isLocal
      ? jsonEncode(['local', workId])
      : jsonEncode(['source', sourceKey, installationId, workId]);

  @override
  bool operator ==(Object other) => other is CoverIdentity && key == other.key;

  @override
  int get hashCode => key.hashCode;
}

String _normalizeSource(String source) => switch (source.toLowerCase()) {
      'eh' || 'exhentai' || 'e-hentai' => 'ehentai',
      'nh' || 'n-hentai' => 'nhentai',
      'picacg' ||
      'jm' ||
      'ehentai' ||
      'nhentai' ||
      'pixiv' ||
      'komiic' ||
      'copy_manga' ||
      'hitomi' ||
      'htmanga' =>
        source.toLowerCase(),
      _ => source,
    };

bool _isPlainId(String id) =>
    id.isNotEmpty &&
    !RegExp(r'[\\/\x00-\x1f\x7f]').hasMatch(id) &&
    !RegExp(r'^(?:[a-z]:|https?:|file:|content:|archive:|data:)',
            caseSensitive: false)
        .hasMatch(id);

String? _numericId(String id, String pattern) =>
    RegExp(pattern, caseSensitive: false).firstMatch(id)?.group(1);

String? _ehId(String id) {
  final direct = RegExp(r'^\d+-[a-z0-9]+$', caseSensitive: false);
  if (direct.hasMatch(id)) return id.toLowerCase();
  final link = normalizeEhGalleryLink(id);
  if (link == null) return null;
  final uri = Uri.parse(link);
  if (uri.userInfo.isNotEmpty || uri.hasPort) return null;
  return getGalleryId(link.toLowerCase());
}

String? _pixivId(String id) {
  if (_isPlainId(id)) return extractPixivNumericId(id);
  final uri = Uri.tryParse(id);
  if (uri == null ||
      !const {'http', 'https'}.contains(uri.scheme) ||
      !const {'pixiv.net', 'www.pixiv.net'}.contains(uri.host.toLowerCase()) ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      !RegExp(r'^/(?:[a-z]{2}/)?artworks/\d+/?$').hasMatch(uri.path)) {
    return null;
  }
  return extractPixivNumericId(id);
}
