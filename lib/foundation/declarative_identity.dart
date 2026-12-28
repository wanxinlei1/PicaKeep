import 'dart:convert';
import 'package:crypto/crypto.dart';

String declarativeLocalId(String installationId, String comicId) =>
    'declarative_${sha256.convert(utf8.encode('$installationId:$comicId'))}';
String declarativeReference(String installationId, String comicId) =>
    'declarative:$installationId:$comicId';
({String installationId, String comicId})? parseDeclarativeReference(
    String target) {
  if (!target.startsWith('declarative:')) return null;
  final first = target.indexOf(':', 12);
  if (first < 0 || first == target.length - 1) return null;
  return (
    installationId: target.substring(12, first),
    comicId: target.substring(first + 1)
  );
}
