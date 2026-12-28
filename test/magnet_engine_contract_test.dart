/// `magnet_engine.dart` 的接口契约测试（计划 80 步骤 7）。
///
/// **纯 Dart**：必须 `import 'package:test/test.dart'`（不是 `flutter_test`），
/// 这样 `dart test test/magnet_engine_contract_test.dart` 能直接跑——它同时证明
/// `magnet_engine.dart` 没有偷偷依赖 Flutter / 平台实现。
///
/// 这里**不测**任何引擎实现（81/82 的行为归各子计划）。本文件只锁三件事：
/// 1. 状态枚举完整（6 种，不多不少）；
/// 2. `start` 的形参/返回类型与快照语义（receivedBytes 单调）能用一个假引擎演示；
/// 3. `UnsupportedMagnetEngine` 的失败面（isAvailable=false，其余全抛）。
///
/// `MagnetTaskSpec.torrentBytes` 优先于 `magnetUri` 是**文档契约**（79 §4.4），
/// 引擎真实行为不在本层可测，故只断言规格对象同时保留两者、并把优先级写进
/// 测试名，防止后来者误以为"给了 torrentBytes 就要清空 magnetUri"。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:picakeep/foundation/magnet_download/magnet_engine.dart';
import 'package:test/test.dart';

/// 只用于验证接口形状的最小假引擎（不实现真正的下载语义）。
class _FakeEngine implements MagnetEngine {
  final StreamController<MagnetEngineSnapshot> _controller =
      StreamController<MagnetEngineSnapshot>.broadcast();

  Stream<MagnetEngineSnapshot>? _stream;
  bool disposed = false;
  bool available = true;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<Stream<MagnetEngineSnapshot>> start(MagnetTaskSpec spec) async {
    if (disposed) {
      throw StateError('engine already disposed');
    }
    // 演示"同 taskId 重复 start 返回既有流"的幂等形状（真实行为归 81/82）。
    return _stream ??= _controller.stream;
  }

  void emit({
    required int received,
    required int total,
    MagnetEngineState state = MagnetEngineState.downloading,
    String? errorMessage,
  }) {
    _controller.add(MagnetEngineSnapshot(
      taskId: 'task-1',
      state: state,
      totalBytes: total,
      receivedBytes: received,
      uploadedBytes: 0,
      downloadSpeed: 0,
      uploadSpeed: 0,
      connectedPeers: 0,
      errorMessage: errorMessage,
    ));
  }

  @override
  Future<void> pause(String taskId) async {}

  @override
  Future<void> resume(String taskId) async {}

  @override
  Future<void> cancel(String taskId) async {}

  @override
  Future<void> dispose() async {
    disposed = true;
    await _controller.close();
  }
}

MagnetTaskSpec _spec({Uint8List? torrentBytes, bool stopSeeding = true}) {
  return MagnetTaskSpec(
    taskId: 'task-1',
    downloadDirectory: '/tmp/magnet/task-1',
    magnetUri: 'magnet:?xt=urn:btih:25198ccc3cd88393897aa5c630eb95d5ec4f695e'
        '&dn=x&tr=http%3A%2F%2Fehtracker.org%2F1%2Fannounce',
    expectedInfoHash: '25198ccc3cd88393897aa5c630eb95d5ec4f695e',
    torrentBytes: torrentBytes,
    stopSeedingAfterComplete: stopSeeding,
  );
}

void main() {
  group('状态机枚举', () {
    test('恰好六种状态且名称固定（81/82 不得新增隐藏态）', () {
      expect(MagnetEngineState.values, hasLength(6));
      expect(
        MagnetEngineState.values.map((e) => e.name).toSet(),
        {'idle', 'downloading', 'paused', 'completed', 'error', 'cancelled'},
      );
    });

    test('非终态 → 终态的四个命名都在枚举里', () {
      // 状态机：idle→downloading→completed；downloading↔paused；
      // 非终态→cancelled/error。本断言只保证实现者有这四种落点可用。
      expect(MagnetEngineState.values,
          containsAll(<MagnetEngineState>[
            MagnetEngineState.downloading,
            MagnetEngineState.paused,
            MagnetEngineState.completed,
            MagnetEngineState.cancelled,
            MagnetEngineState.error,
          ]));
    });
  });

  group('快照与规格模型', () {
    test('快照字段可构造，errorMessage 默认 null', () {
      const snapshot = MagnetEngineSnapshot(
        taskId: 't',
        state: MagnetEngineState.downloading,
        totalBytes: 100,
        receivedBytes: 40,
        uploadedBytes: 5,
        downloadSpeed: 1024,
        uploadSpeed: 0,
        connectedPeers: 3,
      );
      expect(snapshot.totalBytes, 100);
      expect(snapshot.receivedBytes, 40);
      expect(snapshot.uploadedBytes, 5);
      expect(snapshot.downloadSpeed, 1024);
      expect(snapshot.uploadSpeed, 0);
      expect(snapshot.connectedPeers, 3);
      expect(snapshot.errorMessage, isNull);
    });

    test('规格同时保留 torrentBytes 与 magnetUri（torrentBytes 优先是文档契约）', () {
      final bytes = Uint8List.fromList([0x64, 0x65, 0x00]);
      final spec = _spec(torrentBytes: bytes);
      // 两者都保留：实现方按 doc 决定优先用 torrentBytes，而不是让调用方二选一。
      expect(spec.torrentBytes, isNotNull);
      expect(spec.torrentBytes, bytes);
      expect(spec.magnetUri, isNotEmpty);
      expect(spec.expectedInfoHash, hasLength(40));
    });

    test('stopSeedingAfterComplete 默认 true（完成后默认停止做种）', () {
      final spec = MagnetTaskSpec(
        taskId: 't',
        downloadDirectory: '/tmp/t',
        magnetUri: 'magnet:?xt=urn:btih:${'0' * 40}',
        expectedInfoHash: '0' * 40,
      );
      expect(spec.stopSeedingAfterComplete, isTrue);
    });

    test('停止做种可显式关闭', () {
      expect(_spec(stopSeeding: false).stopSeedingAfterComplete, isFalse);
    });
  });

  group('接口可被实现（Stream 形状）', () {
    test('start 返回流；快照 receivedBytes 单调不减', () async {
      final engine = _FakeEngine();
      expect(engine, isA<MagnetEngine>());

      final stream = await engine.start(_spec());
      final received = <int>[];
      final done = Completer<void>();
      final sub = stream.listen(
        (snapshot) => received.add(snapshot.receivedBytes),
        onDone: done.complete,
      );

      engine.emit(received: 0, total: 1000);
      engine.emit(received: 120, total: 1000);
      engine.emit(received: 120, total: 1000);
      engine.emit(received: 480, total: 1000);
      await Future<void>.delayed(Duration.zero);

      expect(received, [0, 120, 120, 480]);
      for (var i = 1; i < received.length; i++) {
        expect(received[i], greaterThanOrEqualTo(received[i - 1]),
            reason: '同一任务 receivedBytes 必须单调不减');
      }

      engine.emit(
          received: 1000,
          total: 1000,
          state: MagnetEngineState.completed);
      await Future<void>.delayed(Duration.zero);
      expect(received.last, 1000);

      await sub.cancel();
      await engine.dispose();
      if (!done.isCompleted) {
        // dispose 关闭 controller 后 onDone 可能已触发；这里只保证不悬挂。
        await done.future.timeout(const Duration(seconds: 1), onTimeout: () {});
      }
    });

    test('同 taskId 重复 start 返回既有流（幂等形状）', () async {
      final engine = _FakeEngine();
      final first = await engine.start(_spec());
      final second = await engine.start(_spec());
      expect(identical(first, second), isTrue);
      await engine.dispose();
    });

    test('dispose 后 start 抛 StateError', () async {
      final engine = _FakeEngine();
      await engine.dispose();
      await expectLater(
          engine.start(_spec()), throwsA(isA<StateError>()));
    });

    test('错误态快照携带 errorMessage', () async {
      final engine = _FakeEngine();
      final stream = await engine.start(_spec());
      final messages = <String?>[];
      final sub = stream.listen((s) => messages.add(s.errorMessage));
      engine.emit(
        received: 10,
        total: 100,
        state: MagnetEngineState.error,
        errorMessage: '磁盘写入失败',
      );
      await Future<void>.delayed(Duration.zero);
      expect(messages, ['磁盘写入失败']);
      await sub.cancel();
      await engine.dispose();
    });
  });

  group('UnsupportedMagnetEngine', () {
    const engine = UnsupportedMagnetEngine();

    test('isAvailable() == false（UI 走禁用态，不抛异常）', () async {
      expect(await engine.isAvailable(), isFalse);
    });

    test('start 抛 UnsupportedError', () async {
      await expectLater(
        engine.start(_spec()),
        throwsA(isA<UnsupportedError>()),
      );
    });

    test('pause / resume / cancel / dispose 也抛 UnsupportedError', () async {
      await expectLater(engine.pause('t'), throwsA(isA<UnsupportedError>()));
      await expectLater(engine.resume('t'), throwsA(isA<UnsupportedError>()));
      await expectLater(engine.cancel('t'), throwsA(isA<UnsupportedError>()));
      await expectLater(engine.dispose(), throwsA(isA<UnsupportedError>()));
    });

    test('异常文案是中文可展示串', () async {
      try {
        await engine.start(_spec());
        fail('应当抛 UnsupportedError');
      } on UnsupportedError catch (e) {
        expect(e.message, contains('磁力引擎'));
      }
    });
  });
}
