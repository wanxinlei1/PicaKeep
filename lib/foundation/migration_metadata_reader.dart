import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:sqlite3/open.dart';

final _inFlightReads = <String, Future<Object?>>{};

/// Settings panels can mount together while a download root is changing. SQLite
/// reads and JSON parsing must not block the UI isolate, and concurrent probes
/// for the same metadata should share one connection. Results are not cached:
/// the next probe must see completed operations and the current download root.
Future<T> readMigrationMetadata<T>(String key, T Function() read) {
  final pending = _inFlightReads[key];
  if (pending != null) return pending as Future<T>;

  late final Future<T> future;
  future = Isolate.run(() {
    // Tests on Windows use the repository DLL. A packaged desktop build uses
    // sqlite3's normal loader when this development-only location is absent.
    if (Platform.isWindows) {
      final library = File('${Directory.current.path}/windows/sqlite3.dll');
      if (library.existsSync()) {
        final path = library.absolute.path;
        open.overrideFor(
            OperatingSystem.windows, () => DynamicLibrary.open(path));
      }
    }
    return read();
  }, debugName: 'migration-metadata')
      .whenComplete(() {
    if (identical(_inFlightReads[key], future)) _inFlightReads.remove(key);
  });
  _inFlightReads[key] = future;
  return future;
}
