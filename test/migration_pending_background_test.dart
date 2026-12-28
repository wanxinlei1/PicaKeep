import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/migration_task_panel.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/migration_checkpoints.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

/// Pending probes may read the small locations/journal files on the caller, but
/// touching download.db synchronously would block the UI before an await yields.
/// Worker isolates do not inherit IOOverrides, so the real DB is still queried.
class _UiFile implements File {
  _UiFile(this.path);
  @override
  final String path;

  @override
  bool existsSync() {
    if (p.basename(path) == 'download.db') {
      throw StateError(
          'download.db was probed synchronously on the UI isolate');
    }
    return false;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  final originalPaths = PathProviderPlatform.instance;
  final originalSettings = List<String>.of(appdata.settings);

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
      );
    }
    workspace = await Directory.systemTemp.createTemp('pk_pending_background_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    await workspace.delete(recursive: true);
  });

  void seedLegacy(String root) {
    Directory(root).createSync(recursive: true);
    final db = sqlite3.open(p.join(root, 'download.db'));
    try {
      db.execute('CREATE TABLE download (id TEXT PRIMARY KEY, title TEXT, '
          'subtitle TEXT, time INT, directory TEXT, size REAL, json TEXT)');
      db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)', [
        'pixiv1',
        'legacy',
        '',
        0,
        'work.png',
        1,
        jsonEncode({'sourceKey': 'pixiv', 'id': 'pixiv1'}),
      ]);
    } finally {
      db.dispose();
    }
  }

  test('legacy count queries the real DB without synchronous UI file access',
      () async {
    final root = p.join(workspace.path, 'count');
    seedLegacy(root);
    final count = await IOOverrides.runZoned(
      () => countPixivEntriesInRoot(root),
      createFile: _UiFile.new,
    );
    expect(count, 1);
  });

  test('concurrent legacy probes share a read without caching old results',
      () async {
    final root = p.join(workspace.path, 'coalesced');
    seedLegacy(root);
    final first = countPixivEntriesInRoot(root);
    final second = countPixivEntriesInRoot(root);
    expect(identical(first, second), isTrue,
        reason: 'Two settings consumers must not rescan the same library');
    expect(await first, 1);
    final db = sqlite3.open(p.join(root, 'download.db'));
    try {
      db.execute('DELETE FROM download');
    } finally {
      db.dispose();
    }
    expect(await countPixivEntriesInRoot(root), 0,
        reason:
            'A later probe must see completed relocation, not cached counts');
  });

  testWidgets(
      'settings panel queries real M1/M3 checkpoints off the UI isolate',
      (tester) async {
    final legacy = p.join(workspace.path, 'legacy');
    final root = p.join(workspace.path, 'batch');
    await tester.runAsync(() async {
      seedLegacy(legacy);
      await PixivLibrary(root).initialize();
      final db = PixivLibrary.openDownloads(root);
      try {
        db.execute('INSERT INTO pixiv_operations VALUES (?,?,?,?,?)',
            ['pending', 'batch', '{}', 'pending', null]);
      } finally {
        db.dispose();
      }
    });
    appdata.settings[22] = legacy;
    appdata.settings[pixivDownloadDirSettingIndex] = root;
    registerMigrationCheckpoints();

    await IOOverrides.runZoned(
      () async {
        await tester.pumpWidget(const MaterialApp(
          home: Scaffold(body: MigrationTaskPanel()),
        ));
        // Isolate replies are real events; pump their fake-clock continuations
        // instead of awaiting an in-flight fake-zone Future inside runAsync.
        for (var attempt = 0;
            attempt < 100 && find.text('有未完成的迁移').evaluate().isEmpty;
            attempt++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
        expect(find.text('有未完成的迁移'), findsOneWidget);
        await tester.tap(find.text('继续'));
        await tester.pumpAndSettle();
        expect(find.text('Pixiv 旧内容归位'), findsOneWidget);
        expect(find.text('Pixiv 文件操作'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
      createFile: _UiFile.new,
    );
  });
}
