import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/archive/archive_image_provider.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';

/// 046 P1：列表封面失败可观测性（D4）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final savedSettings = List<String>.of(appdata.settings);

  setUp(() {
    appdata.settings[44] = '0';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    LogManager.clear();
    clearReportedOnlineCoverFailures();
  });

  tearDown(() {
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    LogManager.clear();
    clearReportedOnlineCoverFailures();
  });

  ComicSource sourceFor(String key) => ComicSource.named(key: key, name: key);

  BaseComic comicFor(String url, {String id = 'fixture-1'}) => CustomComic(
        'title-$id',
        'author-$id',
        url,
        id,
        const <String>[],
        'description-$id',
        'fixture',
      );

  Widget host(Widget child) => MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: 420, height: 420, child: child),
          ),
        ),
      );

  Future<void> pumpTile(
    WidgetTester tester,
    ImageProvider<Object> provider,
    void Function(Object error, StackTrace? stackTrace) onCoverError,
  ) async {
    await tester.pumpWidget(host(DownloadedComicTile(
      name: 'fixture',
      author: '',
      imagePath: File(''),
      imageProvider: provider,
      onCoverError: onCoverError,
      optimizeCoverDecode: false,
      type: null,
      tag: const <String>[],
      size: '',
      onTap: () {},
      onLongTap: () {},
      onSecondaryTap: (_) {},
    )));
    await tester.pump();
  }

  Future<void> waitFor(WidgetTester tester, bool Function() condition) async {
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (condition()) return;
    }
    expect(condition(), isTrue, reason: 'cover state did not settle');
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  }

  test('failure report logs once per source|id|url and redacts secrets', () {
    final source = sourceFor('ehentai');
    final comic = comicFor('https://ehgt.org/t/1.jpg');

    reportOnlineCoverFailure(
        source, comic, const _CoverFailure('Cookie: SECRET=abc'));
    reportOnlineCoverFailure(
        source, comic, const _CoverFailure('a different failure'));

    final logs =
        LogManager.logs.where((entry) => entry.title == 'OnlineCover').toList();
    expect(logs, hasLength(1));
    final log = logs.single;
    expect(log.level, LogLevel.warning);
    expect(log.content, contains('source=ehentai'));
    expect(log.content, contains('id=fixture-1'));
    expect(log.content, contains('url=https://ehgt.org/t/1.jpg'));
    expect(log.content, contains('type=_CoverFailure'));
    expect(log.content, contains('error='));
    expect(log.content, contains('<redacted>'));
    expect(log.content, isNot(contains('SECRET')));
  });

  test('different cards keep independent failure records', () {
    final source = sourceFor('ehentai');
    reportOnlineCoverFailure(source, comicFor('https://ehgt.org/a.jpg'),
        const _CoverFailure('first'));
    reportOnlineCoverFailure(
        source,
        comicFor('https://ehgt.org/b.jpg', id: 'fixture-2'),
        const _CoverFailure('second'));

    expect(LogManager.logs.where((entry) => entry.title == 'OnlineCover'),
        hasLength(2));
  });

  testWidgets('network cover failure shows the icon and calls onCoverError',
      (tester) async {
    final errors = <Object>[];
    final provider = StreamImageProvider(
        () async => Stream<List<int>>.value(const <int>[1, 2, 3]),
        'network_cover::fixture');

    await pumpTile(tester, provider, (error, _) => errors.add(error));

    await waitFor(tester,
        () => find.byIcon(Icons.image_not_supported).evaluate().isNotEmpty);
    expect(errors, hasLength(1));
    await unmount(tester);
  });

  testWidgets('local FileImage failure does not call onCoverError',
      (tester) async {
    var errors = 0;
    await pumpTile(
      tester,
      FileImage(File('/definitely/missing/cover.png')),
      (_, __) => errors++,
    );

    await tester.pump(const Duration(milliseconds: 100));
    await waitFor(tester,
        () => find.byIcon(Icons.image_not_supported).evaluate().isNotEmpty);
    expect(errors, 0);
    await unmount(tester);
  });

  testWidgets('archive cover failure never calls onCoverError', (tester) async {
    var errors = 0;
    await pumpTile(
      tester,
      const _FailingArchiveProvider(),
      (_, __) => errors++,
    );

    await waitFor(tester,
        () => find.byIcon(Icons.image_not_supported).evaluate().isNotEmpty);
    expect(errors, 0);
    await unmount(tester);
  });

  testWidgets('wrapped archive cover failure never calls onCoverError',
      (tester) async {
    var errors = 0;
    await pumpTile(
      tester,
      const ResizeImage(_FailingArchiveProvider(), width: 64),
      (_, __) => errors++,
    );

    await waitFor(tester,
        () => find.byIcon(Icons.image_not_supported).evaluate().isNotEmpty);
    expect(errors, 0);
    await unmount(tester);
  });
}

class _CoverFailure implements Exception {
  const _CoverFailure(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 归档 provider 的真实解压路径不参与本用例：只让 `load` 失败，验证本地
/// 归档失败不会被当成网络封面失败。
class _FailingArchiveProvider extends ArchiveImageProvider {
  const _FailingArchiveProvider()
      : super(
          archivePath: '/missing/archive.zip',
          entryPath: '1.png',
          fileSize: 1,
          mtimeMillis: 1,
        );

  @override
  Future<Uint8List> load(StreamController<ImageChunkEvent> chunkEvents) async {
    throw StateError('archive fixture failure');
  }
}
