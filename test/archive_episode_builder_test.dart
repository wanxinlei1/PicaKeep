import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/archive/archive_episode_builder.dart';
import 'package:picakeep/foundation/archive/archive_models.dart';

ArchiveEntry _imageEntry(String path) => ArchiveEntry(
      path: path,
      size: 0,
      isEncrypted: false,
      isDirectory: false,
    );

ArchiveIndex _index(List<String> paths) => ArchiveIndex(
      archivePath: 'x.zip',
      format: ArchiveFormat.zip,
      isEncrypted: false,
      entries: [for (final path in paths) _imageEntry(path)],
      fileSize: 0,
      mtimeMillis: 0,
    );

String _entryPath(String uri) => parseArchiveUri(uri)!.entryPath;

String _basename(String uri) => _entryPath(uri).split('/').last.toLowerCase();

void main() {
  group('buildArchiveEpisodes 封面排除与章节键', () {
    test('根级封面不单独成章（用户案例：顶层 + cover.jpg + 1/）', () {
      final built = buildArchiveEpisodes(_index([
        '顶层/cover.jpg',
        '顶层/1/01.jpg',
        '顶层/1/02.jpg',
      ]));

      expect(built.episodeFiles.keys.toList(), [0]);
      expect(built.realNames, ['']);
      final pages = built.episodeFiles[0]!;
      expect(pages.length, 2);
      expect(pages.any((uri) => _basename(uri) == 'cover.jpg'), isFalse);
    });

    test('无顶层文件夹同型仍为 1 章', () {
      final built = buildArchiveEpisodes(_index([
        'cover.jpg',
        '1/01.jpg',
        '1/02.jpg',
      ]));

      expect(built.episodeFiles.keys.toList(), [0]);
      expect(built.episodeFiles[0]!.length, 2);
      expect(
        built.episodeFiles[0]!.any((uri) => _basename(uri) == 'cover.jpg'),
        isFalse,
      );
    });

    test('平铺 cover + 1..3 仍为 1 章 3 页', () {
      final built = buildArchiveEpisodes(_index([
        'cover.jpg',
        '1.jpg',
        '2.jpg',
        '3.jpg',
      ]));

      expect(built.episodeFiles.keys.toList(), [0]);
      expect(built.episodeFiles[0]!.length, 3);
      expect(
        built.episodeFiles[0]!.map(_basename).toList(),
        ['1.jpg', '2.jpg', '3.jpg'],
      );
    });

    test('根封面 + 两子目录：键 {1,2} 与块映射对齐', () {
      final built = buildArchiveEpisodes(_index([
        '顶层/cover.jpg',
        '顶层/1/01.jpg',
        '顶层/1/02.jpg',
        '顶层/2/01.jpg',
      ]));

      expect(built.episodeFiles.keys.toList(), [1, 2]);
      expect(built.realNames, ['1', '2']);
      expect(
        built.episodeFiles[1]!.map(_entryPath).toList(),
        ['顶层/1/01.jpg', '顶层/1/02.jpg'],
      );
      expect(
        built.episodeFiles[2]!.map(_entryPath).toList(),
        ['顶层/2/01.jpg'],
      );
    });

    test('仅封面：回退 1 章且页列表仍含封面', () {
      final built = buildArchiveEpisodes(_index(['顶层/cover.jpg']));

      expect(built.episodeFiles.keys.toList(), [0]);
      expect(built.episodeFiles[0]!.length, 1);
      expect(_basename(built.episodeFiles[0]!.single), 'cover.jpg');
    });

    test('子目录按自然序编号（2/ 在 10/ 之前）', () {
      final built = buildArchiveEpisodes(_index([
        '10/01.jpg',
        '2/01.jpg',
      ]));

      expect(built.episodeFiles.keys.toList(), [1, 2]);
      expect(built.realNames, ['2', '10']);
      expect(_entryPath(built.episodeFiles[1]!.single), '2/01.jpg');
    });

    test('根级散图 + 子目录：根章可读、末块不越界', () {
      final built = buildArchiveEpisodes(_index([
        'readme.png',
        '1/01.jpg',
      ]));

      expect(built.episodeFiles.keys.toList(), [1, 2]);
      expect(built.realNames, ['', '1']);
      expect(_basename(built.episodeFiles[1]!.single), 'readme.png');
      expect(_entryPath(built.episodeFiles[2]!.single), '1/01.jpg');
      // 末块读取 ep = 块下标 + 1 = 2，命中而非越界。
      expect(built.episodeFiles[2], isNotNull);
    });

    test('纯多子目录保持 {1,2}（防键统一改坏既有形态）', () {
      final built = buildArchiveEpisodes(_index([
        '1/01.jpg',
        '2/01.jpg',
      ]));

      expect(built.episodeFiles.keys.toList(), [1, 2]);
      expect(built.realNames, ['1', '2']);
      expect(_entryPath(built.episodeFiles[1]!.single), '1/01.jpg');
      expect(_entryPath(built.episodeFiles[2]!.single), '2/01.jpg');
    });
  });
}
