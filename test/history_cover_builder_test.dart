import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/base.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/history_cover.dart';
import 'package:picakeep/components/work_cover.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/cover_decode_target.dart';

History _history(String target) => History(HistoryType.pixiv, DateTime(2026),
    target, '', 'https://example.com/$target.jpg', 1, 1, target);

void main() {
  testWidgets('共享封面入口以身份决定重查，父级新闭包不重复读取', (tester) async {
    var reads = 0;
    Widget page(String identity) => MaterialApp(
          home: WorkCoverBuilder(
            identity: identity,
            resolve: () async {
              reads++;
              return null;
            },
            builder: (_, __) => const SizedBox(),
          ),
        );
    await tester.pumpWidget(page('first'));
    await tester.pumpWidget(page('first'));
    expect(reads, 1);
    await tester.pumpWidget(page('second'));
    expect(reads, 2);
  });

  Uint8List png(int width, int height) => Uint8List.fromList(
      img.encodePng(img.Image(width: width, height: height)));

  Future<void> waitForWidth(WidgetTester tester, int width) async {
    for (var i = 0; i < 80; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump();
      final pixels = find.byType(RawImage);
      if (pixels.evaluate().isNotEmpty &&
          tester.widget<RawImage>(pixels.first).image?.width == width) {
        return;
      }
    }
    fail('历史卡片未显示宽度为 $width 的新图片');
  }

  for (final oldPending in [false, true]) {
    testWidgets('同key流封面资料更新后重新加载真实图片，旧任务${oldPending ? '晚到' : '完成'}不复活',
        (tester) async {
      final gate = Completer<void>();
      var loads = 0;
      var parentBuilds = 0;
      final provider = StreamImageProvider(() async {
        final current = ++loads;
        if (current == 1 && oldPending) await gate.future;
        return Stream<List<int>>.value(current == 1 ? png(2, 3) : png(4, 5));
      }, 'history-stream-generation-$oldPending');

      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (context) {
          parentBuilds++;
          return HistoryCoverBuilder(
            item: _history('one'),
            resolve: (_) async => provider,
            builder: (_, image) => image == null
                ? const SizedBox()
                : Image(
                    image: CoverDecodeTarget(image,
                        frameWidth: 64, frameHeight: 96, fit: BoxFit.cover),
                  ),
          );
        }),
      ));
      if (oldPending) {
        for (var i = 0; i < 4; i++) {
          await tester.pump();
        }
        expect(loads, 1);
      } else {
        await waitForWidth(tester, 2);
      }
      final previousParentBuilds = parentBuilds;
      App.localDataVersion.value++;
      await waitForWidth(tester, 4);
      expect(loads, 2, reason: '同路径的新资料不能从旧 BaseImageProvider 原始字节缓存恢复');
      expect(parentBuilds, previousParentBuilds);

      if (!gate.isCompleted) gate.complete();
      await tester.pump();
      await tester.pump();
      expect(
          tester.widget<RawImage>(find.byType(RawImage).first).image?.width, 4);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    });
  }

  testWidgets('同路径文件替换后资料版本驱动目标解码器显示新图片', (tester) async {
    final directory = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('history_file_version_')))!;
    addTearDown(() async {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      await tester.runAsync(() => directory.delete(recursive: true));
    });
    final file = File('${directory.path}${Platform.pathSeparator}cover.png');
    await tester.runAsync(() => file.writeAsBytes(png(2, 3)));
    var parentBuilds = 0;
    var resolutions = 0;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) {
        parentBuilds++;
        return HistoryCoverBuilder(
          item: _history('file'),
          resolve: (_) async {
            resolutions++;
            return FileImage(file);
          },
          builder: (_, provider) => provider == null
              ? const SizedBox()
              : Image(
                  image: CoverDecodeTarget(provider,
                      frameWidth: 64, frameHeight: 96, fit: BoxFit.cover),
                ),
        );
      }),
    ));
    await waitForWidth(tester, 2);
    final initialParentBuilds = parentBuilds;
    await tester.runAsync(() => file.writeAsBytes(png(6, 7)));
    App.localDataVersion.value++;
    await waitForWidth(tester, 6);
    expect(resolutions, 2);
    expect(parentBuilds, initialParentBuilds);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  for (final prefix in ['local_file::', 'local_cover::']) {
    testWidgets('$prefix 版本封面保留卡片临时读取失败后的五秒自动恢复', (tester) async {
      final savedSettings = List<String>.of(appdata.settings);
      appdata.settings[44] = '1';
      appdata.settings[72] = '0';
      appdata.settings[73] = '0';
      addTearDown(() {
        appdata.settings
          ..clear()
          ..addAll(savedSettings);
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
      });
      var loads = 0;
      var networkErrors = 0;
      final source = StreamImageProvider(() async {
        loads++;
        return Stream<List<int>>.value(loads == 1 ? const [] : png(4, 5));
      }, '${prefix}history-transient-recovery');
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 120,
            height: 180,
            child: HistoryCoverBuilder(
              item: _history('transient'),
              resolve: (_) async => source,
              builder: (_, provider) => DownloadedComicTile(
                name: 'fixture',
                author: '',
                imagePath: File(''),
                imageProvider: provider,
                optimizeCoverDecode: true,
                onCoverError: (_, __) => networkErrors++,
                type: null,
                tag: const [],
                size: '',
                onTap: () {},
                onLongTap: () {},
                onSecondaryTap: (_) {},
              ),
            ),
          ),
        ),
      ));
      for (var i = 0; i < 8; i++) {
        await tester.pump();
      }
      expect(loads, 1);
      expect(find.byIcon(Icons.image_not_supported), findsOneWidget);
      expect(networkErrors, 0, reason: '本地失败不应被包装后的身份误判为网络失败');
      await tester.pump(const Duration(seconds: 4));
      expect(loads, 1);
      await tester.pump(const Duration(seconds: 1));
      await waitForWidth(tester, 4);
      expect(loads, 2);
      expect(networkErrors, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }

  testWidgets('异步封面完成只更新当前卡片，父级重建复用同一任务', (tester) async {
    final pending = Completer<ImageProvider<Object>?>();
    final item = _history('one');
    var calls = 0;
    var parentBuilds = 0;
    Future<ImageProvider<Object>?> resolve(History _) {
      calls++;
      return pending.future;
    }

    Widget page() => MaterialApp(
          home: Builder(builder: (context) {
            parentBuilds++;
            return HistoryCoverBuilder(
              item: item,
              resolve: resolve,
              builder: (_, provider) => Text(provider == null ? '等待' : '已显示'),
            );
          }),
        );

    await tester.pumpWidget(page());
    expect(find.text('等待'), findsOneWidget);
    expect(calls, 1);
    final beforeCompletion = parentBuilds;
    pending.complete(MemoryImage(Uint8List(1)));
    await tester.pump();
    expect(find.text('已显示'), findsOneWidget);
    expect(parentBuilds, beforeCompletion);

    await tester.pumpWidget(page());
    expect(calls, 1);
  });

  testWidgets('条目切换后晚到的旧封面不能覆盖新条目', (tester) async {
    final oldPending = Completer<ImageProvider<Object>?>();
    final newPending = Completer<ImageProvider<Object>?>();
    final oldProvider = MemoryImage(Uint8List.fromList([1]));
    final newProvider = MemoryImage(Uint8List.fromList([2]));
    Future<ImageProvider<Object>?> resolve(History item) =>
        item.target == 'old' ? oldPending.future : newPending.future;

    Widget page(History item) => MaterialApp(
          home: HistoryCoverBuilder(
            item: item,
            resolve: resolve,
            builder: (_, provider) => Text(provider == newProvider
                ? '新封面'
                : provider == oldProvider
                    ? '旧封面'
                    : '等待'),
          ),
        );

    await tester.pumpWidget(page(_history('old')));
    await tester.pumpWidget(page(_history('new')));
    newPending.complete(newProvider);
    await tester.pump();
    oldPending.complete(oldProvider);
    await tester.pump();
    expect(find.text('新封面'), findsOneWidget);
    expect(find.text('旧封面'), findsNothing);
  });

  testWidgets('同一历史对象更新封面地址后重新解析', (tester) async {
    final item = _history('one');
    final covers = <String>[];
    Future<ImageProvider<Object>?> resolve(History item) async {
      covers.add(item.cover);
      return null;
    }

    Widget page() => MaterialApp(
          home: HistoryCoverBuilder(
            item: item,
            resolve: resolve,
            builder: (_, provider) => const SizedBox(),
          ),
        );

    await tester.pumpWidget(page());
    item.cover = 'https://example.com/updated.jpg';
    await tester.pumpWidget(page());
    expect(covers, ['https://example.com/one.jpg', item.cover]);
  });

  testWidgets('本地资料版本变化定点重查，销毁后不再接受通知', (tester) async {
    var calls = 0;
    var parentBuilds = 0;
    Future<ImageProvider<Object>?> resolve(History _) async {
      calls++;
      return null;
    }

    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) {
        parentBuilds++;
        return HistoryCoverBuilder(
          item: _history('one'),
          resolve: resolve,
          builder: (_, provider) => const SizedBox(),
        );
      }),
    ));
    await tester.pump();
    final previousParentBuilds = parentBuilds;
    App.localDataVersion.value++;
    await tester.pump();
    expect(calls, 2);
    expect(parentBuilds, previousParentBuilds);

    await tester.pumpWidget(const SizedBox());
    App.localDataVersion.value++;
    await tester.pump();
    expect(calls, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('解析失败和销毁后的晚到结果都保留占位，不产生异常', (tester) async {
    final pending = Completer<ImageProvider<Object>?>();
    await tester.pumpWidget(MaterialApp(
      home: HistoryCoverBuilder(
        item: _history('one'),
        resolve: (_) => pending.future,
        builder: (_, provider) => const Text('占位'),
      ),
    ));
    pending.completeError(StateError('unavailable'));
    await tester.pump();
    expect(find.text('占位'), findsOneWidget);
    expect(tester.takeException(), isNull);

    final latePending = Completer<ImageProvider<Object>?>();
    await tester.pumpWidget(MaterialApp(
      home: HistoryCoverBuilder(
        item: _history('two'),
        resolve: (_) => latePending.future,
        builder: (_, provider) => const SizedBox(),
      ),
    ));
    await tester.pumpWidget(const SizedBox());
    latePending.complete(MemoryImage(Uint8List(1)));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
