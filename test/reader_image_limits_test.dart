import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/image_loader/reader_image_limits.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';

class _ObservedFile implements File {
  _ObservedFile(this.file, {this.afterStat});
  final File file;
  final Future<void> Function()? afterStat;
  var reads = 0;
  @override
  Future<int> length() async {
    final size = await file.length();
    await afterStat?.call();
    return size;
  }

  @override
  Stream<List<int>> openRead([int? start, int? end]) {
    reads++;
    return file.openRead(start, end);
  }

  @override
  Future<Uint8List> readAsBytes() => file.readAsBytes();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('reader_input_limits_057_');
  });
  tearDownAll(() async {
    expect(root.path.split(Platform.pathSeparator).last,
        startsWith('reader_input_limits_057_'));
    await root.delete(recursive: true);
  });

  test('file stat rejects before opening an oversized body', () async {
    final actual =
        await File('${root.path}/large.bin').writeAsBytes(Uint8List(4096));
    final file = _ObservedFile(actual);
    await expectLater(
        runWithReaderImageReadLimits(
            const ReaderImageReadLimits(maximumBytes: 1024),
            () => readReaderImageFile(file)),
        throwsA(isA<ReaderImageLimit>()));
    expect(file.reads, 0);
    expect((await readReaderImageFile(file)).length, 4096,
        reason: 'non-reader callers keep their original behavior');
  });

  test('file growth after stat is bounded by actual chunks', () async {
    final actual =
        await File('${root.path}/growing.bin').writeAsBytes(Uint8List(100));
    final file = _ObservedFile(actual, afterStat: () async {
      await actual.writeAsBytes(Uint8List(300), mode: FileMode.append);
    });
    await expectLater(
        runWithReaderImageReadLimits(
            const ReaderImageReadLimits(maximumBytes: 200),
            () => readReaderImageFile(file)),
        throwsA(isA<ReaderImageLimit>()));
    expect(file.reads, 1);
  });

  test('stream limit is before accumulation and waits for actual cancellation',
      () async {
    final cancelStarted = Completer<void>(), cancelFinished = Completer<void>();
    final body = StreamController<List<int>>(onCancel: () {
      cancelStarted.complete();
      return cancelFinished.future;
    });
    final progress = StreamController<ImageChunkEvent>.broadcast();
    final provider = StreamImageProvider(() => body.stream, 'bounded-stream');
    var finished = false;
    final checked = expectLater(
        runWithReaderImageReadLimits(
            const ReaderImageReadLimits(maximumBytes: 300),
            () => provider.load(progress)),
        throwsA(isA<ReaderImageLimit>()));
    unawaited(checked.then((_) => finished = true));
    body
      ..add(Uint8List(200))
      ..add(Uint8List(200));
    await cancelStarted.future;
    expect(finished, isFalse);
    cancelFinished.complete();
    await checked;
    await body.close();
    await progress.close();
  });

  test('known oversized headers discard response without consuming its body',
      () async {
    var listened = false, cancelled = 0;
    final body = StreamController<List<int>>(onListen: () => listened = true);
    final progress = StreamController<ImageChunkEvent>.broadcast();
    final provider = StreamImageProvider.withProgress(
        () => StreamImageLoadResult(
            stream: body.stream,
            expectedTotalBytes: 4096,
            cancel: () async {
              cancelled++;
            }),
        'bounded-header');
    await expectLater(
        runWithReaderImageReadLimits(
            const ReaderImageReadLimits(maximumBytes: 1024),
            () => provider.load(progress)),
        throwsA(isA<ReaderImageLimit>()));
    expect(listened, isFalse);
    expect(cancelled, 1);
    unawaited(body.close());
    await progress.close();
  });

}
