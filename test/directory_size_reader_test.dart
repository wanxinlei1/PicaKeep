import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/directory_size_reader.dart';

void main() {
  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_directory_size_');
  });

  tearDown(() async => workspace.delete(recursive: true));

  test('recursive size runs off the caller and preserves nested file totals',
      () async {
    await File(p.join(workspace.path, 'cover.jpg')).writeAsBytes([1, 2, 3]);
    final nested = await Directory(p.join(workspace.path, 'chapter', 'pages'))
        .create(recursive: true);
    await File(p.join(nested.path, '1.jpg'))
        .writeAsBytes(List<int>.filled(17, 0));
    await File(p.join(nested.path, 'empty.jpg')).writeAsBytes([]);
    await Directory(p.join(workspace.path, 'empty')).create();

    final size = await IOOverrides.runZoned(
      () => readDirectorySizeMb(workspace.path),
      createDirectory: (_) =>
          throw StateError('The UI isolate must not enumerate the source tree'),
    );
    expect(size, 20 / 1024 / 1024);
  });

  test('empty directory has zero size', () async {
    expect(await readDirectorySizeMb(workspace.path), 0);
  });

  test('unreadable root still reports a filesystem error for caller fallback',
      () async {
    await expectLater(readDirectorySizeMb(p.join(workspace.path, 'missing')),
        throwsA(isA<FileSystemException>()));
  });
}
