/// Android 磁力下载引擎（libtorrent4j MethodChannel 桥）的验收测试。
///
/// 覆盖 81 计划 §7 的 8 组断言：
/// 1. `defaultChannel` 与 Kotlin `MagnetRuntime.CHANNEL` 逐字一致；
/// 2. `isAvailable` 的非 Android / 可用 / 不可用 / 异常四分支；
/// 3. `start` 的原生参数（`torrentBytes` null 时不传键）与首帧字段；
/// 4. 六态字符串映射 + 未知值 → error；
/// 5. `pause/resume/cancel` 只调同名方法、taskId 正确，cancel 后流发 cancelled
///    并 done；
/// 6. `dispose` 调原生且之后 `pollNow()` 不再调用 transport；
/// 7. 构造引擎自动注册 `LicenseRegistry` 条目 + `third_party/libtorrent4j/`
///    两文件的存在与内容；
/// 8. 同 taskId 幂等（运行中复用 / 暂停态恢复帧序 / cancel 后重建）。
///
/// **全程注入 [MagnetEngineTransport]，不依赖 Android 真机、不发起网络请求。**
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/magnet_download/android_magnet_engine.dart';
import 'package:picakeep/foundation/magnet_download/magnet_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ---------------------------------------------------------------------------
  // 1. 通道常量
  // ---------------------------------------------------------------------------
  group('defaultChannel', () {
    test('等于 shiki.picakeep/magnet_engine（与 Kotlin MagnetRuntime.CHANNEL 逐字一致）',
        () {
      expect(
        AndroidMagnetEngine.defaultChannel,
        'shiki.picakeep/magnet_engine',
      );
    });
  });

  // ---------------------------------------------------------------------------
  // 2. isAvailable 四分支
  // ---------------------------------------------------------------------------
  group('isAvailable', () {
    late _FakeTransport fake;

    setUp(() {
      fake = _FakeTransport();
    });

    test('非 Android → false 且不调用 transport', () async {
      final engine = AndroidMagnetEngine(
        transport: fake.send,
        platformProbe: () => false,
      );
      expect(await engine.isAvailable(), isFalse);
      expect(fake.calls, isEmpty, reason: '能力查询不应触碰原生通道');
      expect(engine.lastUnavailableReason, isNotEmpty);
      await engine.dispose();
    });

    test('原生 {available:true} → true 且 lastUnavailableReason 清空', () async {
      fake.responder = (method, arguments) async =>
          <String, Object?>{'available': true, 'reason': null};
      final engine = AndroidMagnetEngine(
        transport: fake.send,
        platformProbe: () => true,
      );
      expect(await engine.isAvailable(), isTrue);
      expect(engine.lastUnavailableReason, isNull);
      expect(fake.methods, <String>['isAvailable']);
      await engine.dispose();
    });

    test('原生 {available:false, reason:"x"} → false 且 reason 原样保留', () async {
      fake.responder = (method, arguments) async =>
          <String, Object?>{'available': false, 'reason': 'x'};
      final engine = AndroidMagnetEngine(
        transport: fake.send,
        platformProbe: () => true,
      );
      expect(await engine.isAvailable(), isFalse);
      expect(engine.lastUnavailableReason, 'x');
      await engine.dispose();
    });

    test('transport 抛异常 → false 且 lastUnavailableReason 非空', () async {
      fake.responder =
          (method, arguments) async => throw StateError('native exploded');
      final engine = AndroidMagnetEngine(
        transport: fake.send,
        platformProbe: () => true,
      );
      expect(await engine.isAvailable(), isFalse);
      expect(engine.lastUnavailableReason, isNotNull);
      expect(engine.lastUnavailableReason, isNotEmpty);
      await engine.dispose();
    });
  });

  // ---------------------------------------------------------------------------
  // 3. start 参数与首帧
  // ---------------------------------------------------------------------------
  group('start', () {
    late _FakeTransport fake;
    late List<AndroidMagnetEngine> engines;

    setUp(() {
      fake = _FakeTransport();
      engines = <AndroidMagnetEngine>[];
    });

    tearDown(() async {
      for (final engine in engines) {
        await engine.dispose();
      }
    });

    AndroidMagnetEngine newEngine() {
      final engine = AndroidMagnetEngine(
        transport: fake.send,
        platformProbe: () => true,
        interval: const Duration(hours: 1),
      );
      engines.add(engine);
      return engine;
    }

    test('torrentBytes 为 null 时不传该键，其余参数逐项正确', () async {
      fake.responder = (method, arguments) async => switch (method) {
            'start' => <String, Object?>{'ok': true, 'error': null},
            'status' => _status(),
            _ => <String, Object?>{'ok': true},
          };
      final engine = newEngine();
      final spec = _spec(id: 't-null');
      await engine.start(spec);

      final call = fake.firstCall('start')!;
      expect(call.arguments, <String, Object?>{
        'taskId': 't-null',
        'downloadDirectory': '/tmp/magnet/t-null',
        'magnetUri': spec.magnetUri,
        'expectedInfoHash': spec.expectedInfoHash,
        'stopSeedingAfterComplete': true,
      });
      expect(call.arguments!.containsKey('torrentBytes'), isFalse,
          reason: 'null 的 torrentBytes 不应出现在参数里');
    });

    test('torrentBytes 非 null 时原样传 Uint8List', () async {
      fake.responder = (method, arguments) async => switch (method) {
            'start' => <String, Object?>{'ok': true},
            'status' => _status(),
            _ => <String, Object?>{'ok': true},
          };
      final engine = newEngine();
      final bytes = Uint8List.fromList(<int>[0x64, 0x65, 0x00, 0xff]);
      await engine.start(_spec(id: 't-bytes', torrentBytes: bytes));

      final call = fake.firstCall('start')!;
      expect(call.arguments!['torrentBytes'], same(bytes));
      expect(call.arguments!['taskId'], 't-bytes');
    });

    test('返回流先发 downloading 首帧，数值字段按注入 map', () async {
      fake.responder = (method, arguments) async => switch (method) {
            'start' => <String, Object?>{'ok': true},
            'status' => _status(
                state: 'downloading',
                totalBytes: 4096,
                receivedBytes: 1024,
                uploadedBytes: 64,
                downloadSpeed: 512,
                uploadSpeed: 32,
                connectedPeers: 7,
              ),
            _ => <String, Object?>{'ok': true},
          };
      final engine = newEngine();
      final stream = await engine.start(_spec(id: 't-first'));
      final frame = await stream.first.timeout(const Duration(seconds: 2));

      expect(frame.taskId, 't-first');
      expect(frame.state, MagnetEngineState.downloading);
      expect(frame.totalBytes, 4096);
      expect(frame.receivedBytes, 1024);
      expect(frame.uploadedBytes, 64);
      expect(frame.downloadSpeed, 512);
      expect(frame.uploadSpeed, 32);
      expect(frame.connectedPeers, 7);
      expect(frame.errorMessage, isNull);
    });

    test('原生 ok=false → MagnetEngineException（中文原因）', () async {
      fake.responder = (method, arguments) async => switch (method) {
            'start' => <String, Object?>{'ok': false, 'error': '下载目录不可写'},
            _ => <String, Object?>{'ok': true},
          };
      final engine = newEngine();
      await expectLater(
        engine.start(_spec(id: 't-fail')),
        throwsA(
          isA<MagnetEngineException>().having(
            (error) => error.message,
            'message',
            '下载目录不可写',
          ),
        ),
      );
    });
  });

  // ---------------------------------------------------------------------------
  // 4. 状态映射（纯函数）
  // ---------------------------------------------------------------------------
  group('magnetStateFromNative / magnetSnapshotFromNative', () {
    test('六种状态字符串映射到同名枚举', () {
      const mapping = <String, MagnetEngineState>{
        'idle': MagnetEngineState.idle,
        'downloading': MagnetEngineState.downloading,
        'paused': MagnetEngineState.paused,
        'completed': MagnetEngineState.completed,
        'error': MagnetEngineState.error,
        'cancelled': MagnetEngineState.cancelled,
      };
      for (final entry in mapping.entries) {
        expect(magnetStateFromNative(entry.key), entry.value,
            reason: '状态 ${entry.key} 应映射为 ${entry.value.name}');
      }
    });

    test('未知状态字符串 → error，快照 errorMessage 指出原值', () {
      expect(magnetStateFromNative('weird'), MagnetEngineState.error);
      final snapshot = magnetSnapshotFromNative(<String, Object?>{
        'taskId': 't-unknown',
        'state': 'weird',
      });
      expect(snapshot, isNotNull);
      expect(snapshot!.state, MagnetEngineState.error);
      expect(snapshot.errorMessage, isNotNull);
      expect(snapshot.errorMessage, contains('未知的磁力状态'));
      expect(snapshot.errorMessage, contains('weird'));
    });

    test('六态快照的数值字段完整解析', () {
      final snapshot = magnetSnapshotFromNative(<String, Object?>{
        'taskId': 't-map',
        'state': 'paused',
        'totalBytes': 2048,
        'receivedBytes': 512,
        'uploadedBytes': 128,
        'downloadSpeed': 64,
        'uploadSpeed': 16,
        'connectedPeers': 3,
      });
      expect(snapshot, isNotNull);
      expect(snapshot!.taskId, 't-map');
      expect(snapshot.state, MagnetEngineState.paused);
      expect(snapshot.totalBytes, 2048);
      expect(snapshot.receivedBytes, 512);
      expect(snapshot.uploadedBytes, 128);
      expect(snapshot.downloadSpeed, 64);
      expect(snapshot.uploadSpeed, 16);
      expect(snapshot.connectedPeers, 3);
      expect(snapshot.errorMessage, isNull);
    });

    test('error 状态保留原生中文 errorMessage', () {
      final snapshot = magnetSnapshotFromNative(<String, Object?>{
        'taskId': 't-error',
        'state': 'error',
        'errorMessage': '磁力种子出错：磁盘空间不足',
      });
      expect(snapshot!.state, MagnetEngineState.error);
      expect(snapshot.errorMessage, '磁力种子出错：磁盘空间不足');
    });

    test('缺少 taskId 的 map → null（不伪造快照）', () {
      expect(
          magnetSnapshotFromNative(<String, Object?>{'state': 'downloading'}),
          isNull);
    });
  });

  // ---------------------------------------------------------------------------
  // 5. pause / resume / cancel
  // ---------------------------------------------------------------------------
  group('pause / resume / cancel', () {
    late _FakeTransport fake;
    late List<AndroidMagnetEngine> engines;

    setUp(() {
      fake = _FakeTransport();
      fake.responder = (method, arguments) async => switch (method) {
            'start' => <String, Object?>{'ok': true},
            'status' => _status(),
            _ => <String, Object?>{'ok': true},
          };
      engines = <AndroidMagnetEngine>[];
    });

    tearDown(() async {
      for (final engine in engines) {
        await engine.dispose();
      }
    });

    AndroidMagnetEngine newEngine() {
      final engine = AndroidMagnetEngine(
        transport: fake.send,
        platformProbe: () => true,
        interval: const Duration(hours: 1),
      );
      engines.add(engine);
      return engine;
    }

    test('pause 只调用 pause，taskId 正确', () async {
      final engine = newEngine();
      await engine.start(_spec(id: 'life'));
      fake.calls.clear();

      await engine.pause('life');
      expect(fake.methods, <String>['pause']);
      expect(fake.calls.single.arguments, <String, Object?>{'taskId': 'life'});
    });

    test('resume 只调用 resume，taskId 正确', () async {
      final engine = newEngine();
      await engine.start(_spec(id: 'life'));
      fake.calls.clear();

      await engine.resume('life');
      expect(fake.methods, <String>['resume']);
      expect(fake.calls.single.arguments, <String, Object?>{'taskId': 'life'});
    });

    test('cancel 调 cancel 后流发 cancelled 并 done', () async {
      final engine = newEngine();
      final stream = await engine.start(_spec(id: 'life'));
      final events = <MagnetEngineSnapshot>[];
      final done = Completer<void>();
      stream.listen(events.add, onDone: done.complete);
      await Future<void>.delayed(Duration.zero);

      fake.calls.clear();
      await engine.cancel('life');
      await done.future.timeout(const Duration(seconds: 2));

      expect(fake.methods, <String>['cancel']);
      expect(fake.calls.single.arguments, <String, Object?>{'taskId': 'life'});
      expect(events.last.state, MagnetEngineState.cancelled);
      expect(events.last.downloadSpeed, 0);
      expect(events.last.uploadSpeed, 0);
    });

    test('pause/resume 对未知 taskId 仍交给原生（原生 no-op）', () async {
      final engine = newEngine();
      await engine.pause('ghost');
      await engine.resume('ghost');
      expect(fake.methods, <String>['pause', 'resume']);
      expect(fake.calls.first.arguments, <String, Object?>{'taskId': 'ghost'});
    });
  });

  // ---------------------------------------------------------------------------
  // 6. dispose
  // ---------------------------------------------------------------------------
  group('dispose', () {
    late _FakeTransport fake;
    late List<AndroidMagnetEngine> engines;

    setUp(() {
      fake = _FakeTransport();
      fake.responder = (method, arguments) async => switch (method) {
            'start' => <String, Object?>{'ok': true},
            'status' => _status(),
            _ => <String, Object?>{'ok': true},
          };
      engines = <AndroidMagnetEngine>[];
    });

    tearDown(() async {
      for (final engine in engines) {
        await engine.dispose();
      }
    });

    test('调原生 dispose；之后 pollNow 不再调用 transport；start 抛 StateError', () async {
      final engine = AndroidMagnetEngine(
        transport: fake.send,
        platformProbe: () => true,
        interval: const Duration(hours: 1),
      );
      engines.add(engine);
      await engine.start(_spec(id: 'dispose-task'));

      await engine.dispose();
      expect(fake.countOf('dispose'), 1);

      final callsBefore = fake.calls.length;
      await engine.pollNow();
      expect(fake.calls.length, callsBefore, reason: 'dispose 后轮询必须停止');

      await expectLater(
        engine.start(_spec(id: 'after-dispose')),
        throwsA(isA<StateError>()),
      );
      // 重复 dispose 必须安全（81 §4 P0-1 的可重复调用约定）。
      await engine.dispose();
      expect(fake.countOf('dispose'), 1);
    });
  });

  // ---------------------------------------------------------------------------
  // 7. 许可证与 third_party 留档
  // ---------------------------------------------------------------------------
  group('许可证与 third_party 留档', () {
    test('构造引擎后 LicenseRegistry 自动出现 libtorrent4j+MIT 与 libtorrent+BSD',
        () async {
      // 构造即注册（static 防重复）；不依赖任何 UI 入口。
      final engine = AndroidMagnetEngine(
        transport: _FakeTransport().send,
        platformProbe: () => false,
      );
      final entries = await LicenseRegistry.licenses.toList();
      String textFor(String package) => entries
          .where((entry) => entry.packages.contains(package))
          .map((entry) =>
              entry.paragraphs.map((paragraph) => paragraph.text).join('\n'))
          .join('\n');

      final libtorrent4jText = textFor('libtorrent4j');
      expect(libtorrent4jText, isNotEmpty);
      expect(libtorrent4jText.toUpperCase(), contains('MIT'));
      expect(libtorrent4jText, contains('Alden Torres'));

      final libtorrentText = textFor('libtorrent');
      expect(libtorrentText, isNotEmpty);
      expect(libtorrentText.toUpperCase(), contains('BSD'));
      expect(libtorrentText, contains('Arvid Norberg'));
      await engine.dispose();
    });

    test('third_party 两文件存在，SOURCE.txt 记录坐标与字节数', () {
      const dir = 'third_party/libtorrent4j';
      final license = File('$dir/LICENSE.md');
      expect(license.existsSync(), isTrue, reason: '缺少 LICENSE.md');
      final licenseText = license.readAsStringSync();
      expect(licenseText.toUpperCase(), contains('MIT'));
      expect(licenseText.toUpperCase(), contains('BSD-3-CLAUSE'));
      expect(licenseText, contains('Alden Torres'));
      expect(licenseText, contains('Arvid Norberg'));

      final source = File('$dir/SOURCE.txt');
      expect(source.existsSync(), isTrue, reason: '缺少 SOURCE.txt');
      final text = source.readAsStringSync();
      expect(text, contains('org.libtorrent4j:libtorrent4j:2.1.0-35'));
      expect(
        text,
        contains('org.libtorrent4j:libtorrent4j-android-arm64:2.1.0-35'),
      );
      expect(text, contains('824,278'));
      expect(text, contains('6,203,438'));
      expect(text, contains('https://github.com/aldenml/libtorrent4j'));
      expect(text, contains('进程内 JNI'));
      expect(text, contains('未修改'));
    });
  });

  // ---------------------------------------------------------------------------
  // 8. 同 taskId 幂等（三态）
  // ---------------------------------------------------------------------------
  group('同 taskId 幂等', () {
    late _FakeTransport fake;
    late List<AndroidMagnetEngine> engines;

    setUp(() {
      fake = _FakeTransport();
      engines = <AndroidMagnetEngine>[];
    });

    tearDown(() async {
      for (final engine in engines) {
        await engine.dispose();
      }
    });

    AndroidMagnetEngine newEngine() {
      final engine = AndroidMagnetEngine(
        transport: fake.send,
        platformProbe: () => true,
        interval: const Duration(hours: 1),
      );
      engines.add(engine);
      return engine;
    }

    test('运行中第二次 start：transport 收到两次 start，但返回同一 stream', () async {
      fake.responder = (method, arguments) async => switch (method) {
            'start' => <String, Object?>{'ok': true},
            'status' => _status(),
            _ => <String, Object?>{'ok': true},
          };
      final engine = newEngine();
      final first = await engine.start(_spec(id: 'run'));
      final second = await engine.start(_spec(id: 'run'));

      expect(identical(first, second), isTrue);
      expect(fake.countOf('start'), 2, reason: 'start 必须总是先调原生');
      expect(fake.countOf('status'), 1, reason: '复用流时不应重新取首帧');
    });

    test('暂停态第二次 start：paused → downloading 的帧顺序', () async {
      var nativeState = 'paused';
      fake.responder = (method, arguments) async => switch (method) {
            'start' => <String, Object?>{'ok': true},
            'status' => _status(state: nativeState),
            _ => <String, Object?>{'ok': true},
          };
      final engine = newEngine();
      final stream = await engine.start(_spec(id: 'resume'));
      final events = <MagnetEngineSnapshot>[];
      final done = Completer<void>();
      stream.listen(events.add, onDone: done.complete);
      await Future<void>.delayed(Duration.zero);
      expect(events.map((event) => event.state), <MagnetEngineState>[
        MagnetEngineState.paused,
      ]);

      final again = await engine.start(_spec(id: 'resume'));
      expect(identical(stream, again), isTrue);

      // 原生在第二次 start 里已恢复；下一拍 status 变 downloading。
      nativeState = 'downloading';
      await engine.pollNow();
      await Future<void>.delayed(Duration.zero);

      expect(events.map((event) => event.state), <MagnetEngineState>[
        MagnetEngineState.paused,
        MagnetEngineState.downloading,
      ]);
      expect(fake.countOf('start'), 2);
    });

    test('cancel 后旧流 done，新流可发帧（终态重建）', () async {
      fake.responder = (method, arguments) async => switch (method) {
            'start' => <String, Object?>{'ok': true},
            'status' => _status(),
            _ => <String, Object?>{'ok': true},
          };
      final engine = newEngine();
      final oldStream = await engine.start(_spec(id: 'rebuild'));
      final oldEvents = <MagnetEngineSnapshot>[];
      final oldDone = Completer<void>();
      oldStream.listen(oldEvents.add, onDone: oldDone.complete);
      await Future<void>.delayed(Duration.zero);

      await engine.cancel('rebuild');
      await oldDone.future.timeout(const Duration(seconds: 2));
      expect(oldEvents.last.state, MagnetEngineState.cancelled);

      final newStream = await engine.start(_spec(id: 'rebuild'));
      expect(identical(oldStream, newStream), isFalse);
      final newFrame =
          await newStream.first.timeout(const Duration(seconds: 2));
      expect(newFrame.state, MagnetEngineState.downloading);
      expect(fake.countOf('start'), 2);
    });

    test('暂停取消订阅后再 start：换新流且可再次 listen（回归：Stream 已被监听）', () async {
      fake.responder = (method, arguments) async => switch (method) {
            'start' => <String, Object?>{'ok': true},
            'status' => _status(state: 'paused'),
            _ => <String, Object?>{'ok': true},
          };
      final engine = newEngine();
      final first = await engine.start(_spec(id: 'relisten'));
      final firstEvents = <MagnetEngineSnapshot>[];
      final subscription = first.listen(firstEvents.add);
      await Future<void>.delayed(Duration.zero);
      // 模拟暂停：83 的 await-for 退出时会取消订阅；单订阅流此后不能再 listen。
      await subscription.cancel();

      final second = await engine.start(_spec(id: 'relisten'));
      expect(identical(first, second), isFalse, reason: '取消订阅后必须换新流');
      final secondEvents = <MagnetEngineSnapshot>[];
      second.listen(secondEvents.add);
      await Future<void>.delayed(Duration.zero);
      expect(secondEvents, isNotEmpty, reason: '新流必须能收到首帧');
      expect(secondEvents.last.state, MagnetEngineState.paused);
      expect(fake.countOf('start'), 2);
    });
  });
}

// -----------------------------------------------------------------------------
// 测试替身与辅助
// -----------------------------------------------------------------------------

class _Call {
  const _Call(this.method, this.arguments);

  final String method;
  final Map<String, Object?>? arguments;
}

class _FakeTransport {
  final List<_Call> calls = <_Call>[];

  Future<Object?> Function(String method, Map<String, Object?>? arguments)?
      responder;

  Future<Object?> send(String method, Map<String, Object?>? arguments) async {
    calls.add(_Call(method, arguments));
    final handler = responder;
    if (handler == null) {
      return null;
    }
    return handler(method, arguments);
  }

  List<String> get methods => calls.map((call) => call.method).toList();

  int countOf(String method) =>
      calls.where((call) => call.method == method).length;

  _Call? firstCall(String method) {
    for (final call in calls) {
      if (call.method == method) {
        return call;
      }
    }
    return null;
  }
}

Map<String, Object?> _status({
  String state = 'downloading',
  int totalBytes = 1000,
  int receivedBytes = 100,
  int uploadedBytes = 0,
  int downloadSpeed = 0,
  int uploadSpeed = 0,
  int connectedPeers = 0,
}) =>
    <String, Object?>{
      'state': state,
      'totalBytes': totalBytes,
      'receivedBytes': receivedBytes,
      'uploadedBytes': uploadedBytes,
      'downloadSpeed': downloadSpeed,
      'uploadSpeed': uploadSpeed,
      'connectedPeers': connectedPeers,
    };

MagnetTaskSpec _spec({
  String id = 'task-1',
  Uint8List? torrentBytes,
  bool stopSeeding = true,
}) =>
    MagnetTaskSpec(
      taskId: id,
      downloadDirectory: '/tmp/magnet/$id',
      magnetUri: 'magnet:?xt=urn:btih:25198ccc3cd88393897aa5c630eb95d5ec4f695e'
          '&dn=x&tr=http%3A%2F%2Fehtracker.org%2F1%2Fannounce',
      expectedInfoHash: '25198ccc3cd88393897aa5c630eb95d5ec4f695e',
      torrentBytes: torrentBytes,
      stopSeedingAfterComplete: stopSeeding,
    );
