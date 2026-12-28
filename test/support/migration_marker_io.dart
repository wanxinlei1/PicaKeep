import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Injects a filesystem change during the real target marker write. Other files
/// retain their native implementations, including database existence checks.
Future<T> runWithMigrationMarkerWrite<T>({
  required String root,
  required Future<T> Function() body,
  required Future<void> Function() afterWrite,
}) =>
    IOOverrides.runWithIOOverrides(
      body,
      _MigrationMarkerIo(p.join(root, '.nomedia'), afterWrite),
    );

final class _MigrationMarkerIo extends IOOverrides {
  _MigrationMarkerIo(this.markerPath, this.afterWrite);

  final String markerPath;
  final Future<void> Function() afterWrite;

  @override
  File createFile(String path) {
    final actual = super.createFile(path);
    return p.equals(p.normalize(path), p.normalize(markerPath))
        ? _MigrationMarkerFile(actual, afterWrite)
        : actual;
  }
}

class _MigrationMarkerFile implements File {
  _MigrationMarkerFile(this.actual, this.afterWrite);

  final File actual;
  final Future<void> Function() afterWrite;

  @override
  String get path => actual.path;

  @override
  Future<bool> exists() => actual.exists();

  @override
  Future<File> writeAsString(
    String contents, {
    Encoding encoding = utf8,
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    await actual.writeAsString(contents,
        encoding: encoding, mode: mode, flush: flush);
    await afterWrite();
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
