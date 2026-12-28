/// [createMagnetEngine] 平台分派与 [OnlineDownloadManager.magnetDownloadSupported]
/// 缓存行为的测试（83 步骤 7-C）。
///
/// 必须用 `flutter test`：工厂 import 81/82 的平台实现（Flutter 依赖）。
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/magnet_download/android_magnet_engine.dart';
import 'package:picakeep/foundation/magnet_download/magnet_engine.dart';
import 'package:picakeep/foundation/magnet_download/magnet_engine_factory.dart';
import 'package:picakeep/foundation/magnet_download/windows_magnet_engine.dart';
import 'package:picakeep/foundation/online_download_manager.dart';

class _FakeEngine implements MagnetEngine {
  int isAvailableCalls = 0;

  @override
  Future<bool> isAvailable() async {
    isAvailableCalls++;
    return true;
  }

  @override
  Future<Stream<MagnetEngineSnapshot>> start(MagnetTaskSpec spec) async =>
      const Stream<MagnetEngineSnapshot>.empty();

  @override
  Future<void> pause(String taskId) async {}

  @override
  Future<void> resume(String taskId) async {}

  @override
  Future<void> cancel(String taskId) async {}

  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() => debugMagnetEngineFactory = null);

  test('⑲ android / windows 分别返回平台实现', () {
    expect(createMagnetEngine(platformOverride: TargetPlatform.android),
        isA<AndroidMagnetEngine>());
    expect(createMagnetEngine(platformOverride: TargetPlatform.windows),
        isA<WindowsMagnetEngine>());
  });

  test('⑳ linux 返回 UnsupportedMagnetEngine 且 isAvailable=false', () async {
    final engine = createMagnetEngine(platformOverride: TargetPlatform.linux);
    expect(engine, isA<UnsupportedMagnetEngine>());
    expect(await engine.isAvailable(), isFalse);
  });

  test('㉑ debugMagnetEngineFactory 注入优先于平台分派', () {
    final fake = _FakeEngine();
    debugMagnetEngineFactory = () => fake;

    final engine = createMagnetEngine(platformOverride: TargetPlatform.windows);

    expect(identical(engine, fake), isTrue);
  });

  test('㉒ magnetDownloadSupported 只探活一次（二次命中缓存）', () async {
    final fake = _FakeEngine();
    debugMagnetEngineFactory = () => fake;
    final manager = OnlineDownloadManager.forTesting(
        downloadRoot: Directory.systemTemp.path);
    addTearDown(manager.version.dispose);
    addTearDown(() => manager.removeAll(
        manager.tasks.map((task) => task.id).toList(growable: false)));

    expect(await manager.magnetDownloadSupported(), isTrue);
    expect(await manager.magnetDownloadSupported(), isTrue);
    expect(fake.isAvailableCalls, 1, reason: '第二次必须命中 Future 缓存，不能再探活');
  });

  test('未知平台也返回 UnsupportedMagnetEngine', () async {
    final engine = createMagnetEngine(platformOverride: TargetPlatform.fuchsia);
    expect(engine, isA<UnsupportedMagnetEngine>());
    expect(await engine.isAvailable(), isFalse);
  });
}
