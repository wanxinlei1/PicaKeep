import 'dart:io';
import 'dart:isolate';

/// Scan a directly accessible directory without keeping the UI isolate inside a
/// recursive list/stat loop. The worker owns all filesystem objects; callers
/// only send a path and receive the same MiB estimate used by local libraries.
Future<double> readDirectorySizeMb(String path) => Isolate.run(() {
      double bytes = 0;
      for (final entity in Directory(path).listSync(recursive: true)) {
        if (entity is File) {
          try {
            bytes += entity.lengthSync();
          } catch (_) {}
        }
      }
      return bytes / 1024 / 1024;
    }, debugName: 'local-directory-size');
