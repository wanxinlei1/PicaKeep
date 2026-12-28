import 'package:path/path.dart' as p;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'dart:convert';
import 'dart:io';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'adapter.dart';
import 'definition.dart';
import 'runtime.dart';
import 'store.dart';

class DeclarativeSources {
  static DeclarativeSourceStore? _store;
  static final runtimes = <String, DeclarativeRuntime>{};

  /// Substitute only the transport/runtime construction in isolated UI tests.
  /// Installation validation, persisted identity and publication stay real.
  @visibleForTesting
  static DeclarativeRuntime Function(InstalledDeclarativeSource)?
      runtimeFactoryOverride;
  static DeclarativeRuntime _runtime(InstalledDeclarativeSource record) =>
      runtimeFactoryOverride?.call(record) ?? store.runtime(record);
  static DeclarativeSourceStore get store => _store ??=
      DeclarativeSourceStore(p.join(App.dataPath, 'declarative_sources'));
  static Future<void> load() async {
    await store.load();
    for (final record in store.installed.values) {
      try {
        await register(record);
      } catch (_) {
        store.errors.add('${record.definition.name} 运行资料无效，在线入口已隔离；本地资料保留');
      }
    }
  }

  static Future<void> install(SourceDefinition definition,
      {required String provenance,
      bool update = false,
      String? restoreInstallationId}) async {
    DeclarativeRuntime? prepared;
    ComicSource? source;
    try {
      await store.install(definition,
          provenance: provenance,
          update: update,
          restoreInstallationId: restoreInstallationId,
          beforeCommit: (record) async {
        prepared = _runtime(record);
        source = declarativeComicSource(
            prepared!, store.dataPath(record.installationId));
        await source!.loadData();
      });
      _publish(prepared!, source!);
    } catch (_) {
      prepared?.transport.close();
      rethrow;
    }
  }

  static Future<void> register(InstalledDeclarativeSource record) async {
    final runtime = _runtime(record);
    final source =
        declarativeComicSource(runtime, store.dataPath(record.installationId));
    try {
      await source.loadData();
    } catch (_) {
      runtime.transport.close();
      rethrow;
    }
    _publish(runtime, source);
  }

  static void _publish(DeclarativeRuntime runtime, ComicSource source) {
    final record = runtime;
    final previous = runtimes[record.definition.key];
    if (previous != null &&
        previous.definition.revision != record.definition.revision) {
      OnlineDownloadManager.instance.pauseSource(record.definition.key);
    }
    runtimes[record.definition.key] = runtime;
    ComicSource.sources
        .removeWhere((source) => source.key == record.definition.key);
    ComicSource.sources.add(source);
    final registry = ExploreBindings.instance?.registry;
    registry?.unregister(record.definition.key);
    if (runtime.definition.endpoint('browse') != null) {
      registry?.register(DeclarativeExploreProvider(runtime));
    }
    ComicSource.notifyAvailabilityChanged(record.definition.key);
    previous?.transport.close();
  }

  static void registerRuntimeForTesting(DeclarativeRuntime runtime) {
    runtimes[runtime.definition.key] = runtime;
    ComicSource.sources.removeWhere((s) => s.key == runtime.definition.key);
    ComicSource.sources.add(declarativeComicSource(
        runtime, store.dataPath(runtime.installationId)));
  }

  static bool isTaskCurrent(
      String key, String installationId, String revision) {
    final runtime = runtimes[key];
    return runtime != null &&
        ComicSource.find(key)?.isEnabled == true &&
        runtime.installationId == installationId &&
        runtime.definition.revision == revision;
  }

  static Future<void> _credentialTail = Future.value();

  /// Clear one installation locally, including an account isolated at startup.
  static Future<void> clearCredentials(String key) {
    final task = _credentialTail.then((_) => _clearCredentials(key));
    _credentialTail =
        task.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return task;
  }

  static Future<void> _clearCredentials(String key) async {
    final runtime = runtimes[key];
    if (runtime != null) return runtime.forgetCredentials();
    final record = store.installed[key];
    if (record == null) throw StateError('源定义已移除');
    final path = store.dataPath(record.installationId);
    final file = File(path);
    final contents = await file.exists() ? await file.readAsString() : null;
    final decoded =
        contents == null ? <String, dynamic>{} : jsonDecode(contents);
    if (decoded is! Map) throw const FormatException('源数据无效，未更改本地资料');
    final before = Map<String, dynamic>.from(decoded);
    final source = ComicSource.named(
        key: key,
        name: record.definition.name,
        sourceDataPath: path,
        data: before);
    final cookieFile = File('$path.cookies.db');
    final jar =
        await cookieFile.exists() ? CookieJarSql(cookieFile.path) : null;
    final cookies = jar?.snapshotAll();
    try {
      source.data
        ..remove('token')
        ..remove('authOrigin')
        ..remove('sessionIdentity')
        ..remove('name');
      await source.saveData();
      jar?.deleteAll();
    } catch (_) {
      if (cookies != null) jar?.restoreSnapshot(cookies);
      try {
        if (contents != null) await file.writeAsString(contents, flush: true);
      } catch (_) {}
      rethrow;
    } finally {
      jar?.dispose();
    }
    await register(record);
  }

  static Future<void> remove(String key) async {
    await store.remove(key);
    OnlineDownloadManager.instance.pauseSource(key);
    runtimes.remove(key)?.transport.close();
    ComicSource.sources.removeWhere((source) => source.key == key);
    ExploreBindings.instance?.registry.unregister(key);
    ComicSource.notifyAvailabilityChanged(key);
  }
}
