import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:sqlite3/open.dart';

bool _inMigrationWorker = false;

/// Runs filesystem metadata and SQLite work away from the frame-producing
/// isolate. Only paths and plain result data may cross this boundary; database
/// connections and file handles must be opened and closed inside [operation].
Future<T> runMigrationIo<T>(FutureOr<T> Function() operation) async {
  if (_inMigrationWorker || IOOverrides.current != null) return operation();
  String? sqliteLibrary;
  if (Platform.isWindows) {
    final library = File('${Directory.current.path}/windows/sqlite3.dll');
    if (await library.exists()) sqliteLibrary = library.absolute.path;
  }
  return Isolate.run(() async {
    _inMigrationWorker = true;
    if (sqliteLibrary != null) {
      open.overrideFor(
          OperatingSystem.windows, () => DynamicLibrary.open(sqliteLibrary!));
    }
    return operation();
  });
}

bool get isMigrationIoWorker => _inMigrationWorker;
