import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import 'definition.dart';
import 'runtime.dart';

class InstalledDeclarativeSource {
  const InstalledDeclarativeSource(
      this.definition, this.installationId, this.provenance);
  final SourceDefinition definition;
  final String installationId;
  final String provenance;
  Map<String, dynamic> toJson() => {
        'definition': definition.json,
        'installationId': installationId,
        'provenance': provenance
      };
}

class DeclarativeSourceStore {
  DeclarativeSourceStore(this.root);
  final String root;
  final installed = <String, InstalledDeclarativeSource>{};
  final errors = <String>[];
  final tombstones = <Map<String, dynamic>>[];
  Future<void> _tail = Future.value();
  String dataPath(String installationId) =>
      p.join(root, 'data', '$installationId.data');
  String definitionPath(String installationId) =>
      p.join(root, 'definitions', '$installationId.json');
  String get _index => p.join(root, 'installations.json');
  Future<void> load() async {
    installed.clear();
    errors.clear();
    tombstones.clear();
    final file = File(_index);
    if (!await file.exists()) return;
    Map value;
    try {
      value = jsonDecode(await file.readAsString()) as Map;
    } catch (_) {
      errors.add('自定义源安装索引损坏；本地下载仍保留，可重新导入配置');
      return;
    }
    if (value['version'] != 1 ||
        value['installed'] is! List ||
        (value['tombstones'] != null && value['tombstones'] is! List)) {
      errors.add('自定义源安装索引格式不支持；其它源和本地资料保留');
      return;
    }
    for (final raw in value['tombstones'] as List? ?? []) {
      if (raw is Map &&
          raw['installationId'] is String &&
          RegExp(r'^[a-f0-9-]{36}$').hasMatch(raw['installationId'])) {
        tombstones.add(Map<String, dynamic>.from(raw));
      } else {
        errors.add('一个已移除源身份无效，已隔离');
      }
    }
    final identities = <String>{};
    for (final raw in value['installed'] as List) {
      try {
        final record = raw as Map;
        final id = record['installationId'] as String;
        if (!RegExp(r'^[a-f0-9-]{36}$').hasMatch(id) || !identities.add(id)) {
          throw const FormatException('安装身份无效');
        }
        final definition =
            SourceDefinition.parse(jsonEncode(record['definition']));
        if (installed.containsKey(definition.key)) {
          throw const FormatException('重复源身份');
        }
        installed[definition.key] = InstalledDeclarativeSource(
            definition, id, record['provenance'] as String);
      } catch (_) {
        errors.add('一个源配置无效，已隔离；其它源仍可用');
      }
    }
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<void> _commit(Map<String, InstalledDeclarativeSource> candidate,
      List<Map<String, dynamic>> retired) async {
    await Directory(root).create(recursive: true);
    final file = File('$_index.tmp');
    await file.writeAsString(
        jsonEncode({
          'version': 1,
          'installed': candidate.values.map((x) => x.toJson()).toList(),
          'tombstones': retired
        }),
        flush: true);
    await file.rename(_index);
    installed
      ..clear()
      ..addAll(candidate);
    tombstones
      ..clear()
      ..addAll(retired);
  }

  Future<InstalledDeclarativeSource> install(SourceDefinition definition,
          {required String provenance,
          bool update = false,
          String? restoreInstallationId,
          Future<void> Function(InstalledDeclarativeSource)? beforeCommit}) =>
      _serial(() async {
        final old = installed[definition.key];
        if (old != null && !update) {
          throw const FormatException('同名源已安装，请使用明确的更新操作');
        }
        if (old == null && update) throw const FormatException('待更新源已不存在');
        if (old != null && old.provenance != provenance) {
          throw const FormatException('更新配置来源与安装来源不一致');
        }
        if (old != null &&
            old.definition.revision == definition.revision &&
            jsonEncode(old.definition.json) != jsonEncode(definition.json)) {
          throw const FormatException('配置内容改变时必须更新 revision，旧任务仍固定原修订');
        }
        if (restoreInstallationId != null &&
            (old != null ||
                !tombstones.any((retired) =>
                    retired['installationId'] == restoreInstallationId &&
                    retired['sourceKey'] == definition.key &&
                    retired['provenance'] == provenance &&
                    matchingOrigins(
                        retired['origins'], definition.json['origins'])))) {
          throw const FormatException('恢复身份与原源来源或权限不匹配');
        }
        // Fresh installations never claim credentials from removed definitions.
        // Restoration is a separate, explicitly confirmed and matched operation.
        final record = InstalledDeclarativeSource(
            definition,
            old?.installationId ?? restoreInstallationId ?? const Uuid().v4(),
            provenance);
        await beforeCommit?.call(record);
        final contents = jsonEncode(definition.json);
        final digest = sha256.convert(utf8.encode(contents)).toString();
        final revision = File(
            p.join(root, 'revisions', record.installationId, '$digest.json'));
        await revision.parent.create(recursive: true);
        if (!await revision.exists()) {
          await revision.writeAsString(contents, flush: true);
        }
        await _commit(
            {...installed, definition.key: record},
            tombstones
                .where((retired) =>
                    retired['installationId'] != restoreInstallationId)
                .toList());
        // This is only an editable/exportable copy. Startup trusts the committed
        // revision in the index, never external edits to this path.
        try {
          final copy = File(definitionPath(record.installationId));
          await copy.parent.create(recursive: true);
          await copy.writeAsString(contents, flush: true);
        } catch (_) {/* The committed revision remains authoritative. */}
        return record;
      });
  Future<void> remove(String key) => _serial(() async {
        final old = installed[key];
        if (old == null) return;
        final candidate =
            Map<String, InstalledDeclarativeSource>.from(installed)
              ..remove(key);
        await _commit(candidate, [
          ...tombstones,
          {
            'sourceKey': key,
            'installationId': old.installationId,
            'provenance': old.provenance,
            'origins': old.definition.json['origins'],
            'revision': old.definition.revision,
            'name': old.definition.name
          }
        ]);
        // Definition copies and runtime data are retained. The committed index alone
        // controls online registration; downloaded/credential paths are never deleted.
      });
  static bool matchingOrigins(Object? first, Object? second) {
    if (first is! Map || second is! Map) return false;
    for (final purpose in ['api', 'image', 'auth', 'update']) {
      final left = (first[purpose] as List? ?? []).toSet();
      final right = (second[purpose] as List? ?? []).toSet();
      if (left.length != right.length || !left.containsAll(right)) return false;
    }
    return true;
  }

  DeclarativeRuntime runtime(InstalledDeclarativeSource source) =>
      DeclarativeRuntime(source.definition, source.installationId);
}
