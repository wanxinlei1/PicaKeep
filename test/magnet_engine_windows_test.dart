/// Windows 磁力下载引擎（aria2 sidecar）的验收测试。
///
/// 覆盖 82 计划 §7 的正向/反向断言：
/// 1. 随包二进制与 GPLv2 合规文件自检（真实文件 + 真实 exe `--version`）；
/// 2. `Aria2BinaryProvider` 的释放/SHA256/版本校验（注入 fake，不碰真实 asset）；
/// 3. `tellStatus` → 快照的状态映射与字段解析（纯函数）；
/// 4. JSON-RPC 客户端的结果/错误解析；
/// 5. `start` 的 `.torrent` 与磁力两条路径（注入 transport，断言 RPC 参数）；
/// 6. `pause` / `resume` / `cancel` / `dispose` 的 RPC 序列与流终态；
/// 7. `isAvailable` 的三条分支；
/// 8. 完成后停做种的 `pause` 是否有发出；
/// 9. 终态后不再 `tellStatus`；
/// 10. 同 taskId 幂等（运行中 / 已暂停 / 已终态）。
///
/// 全程不启动真实 aria2 进程、不联网；唯一的真实执行是第 1 组对随包
/// `aria2c.exe --version` 的本地调用（无网络参数，立即退出）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/magnet_download/aria2_client.dart';
import 'package:picakeep/foundation/magnet_download/magnet_engine.dart';
import 'package:picakeep/foundation/magnet_download/windows_magnet_engine.dart';

void main() {
  // ---------------------------------------------------------------------------
  // 1. 随包二进制与 GPLv2 合规文件
  // ---------------------------------------------------------------------------
  group('随包 aria2 与 GPL 合规文件', () {
    const dir = 'third_party/aria2';

    test('aria2c.exe 存在且 SHA256 与 SOURCE.txt 一致', () {
      final exe = File(p.join(dir, 'aria2c.exe'));
      expect(exe.existsSync(), isTrue, reason: '缺少随包 aria2c.exe');
      expect(exe.lengthSync(), greaterThan(1024 * 1024),
          reason: 'aria2c.exe 体积异常，疑似占位文件');

      final source = File(p.join(dir, 'SOURCE.txt')).readAsStringSync();
      final match = RegExp(
        r'^aria2c\.exe SHA256:\s*([0-9A-Fa-f]+)',
        multiLine: true,
      ).firstMatch(source);
      expect(match, isNotNull, reason: 'SOURCE.txt 缺少 aria2c.exe SHA256');

      final expected = match!.group(1)!.toUpperCase();
      final actual =
          sha256.convert(exe.readAsBytesSync()).toString().toUpperCase();
      expect(actual, expected, reason: '随包 exe 与 SOURCE.txt 记录的 SHA256 不一致');
    });

    test('SOURCE.txt 记录版本/源码/字节数与 GPLv2 §3(b) 书面要约', () {
      final source = File(p.join(dir, 'SOURCE.txt')).readAsStringSync();
      expect(source, contains('版本: 1.37.0'));
      expect(source, contains('aria2-1.37.0-win-64bit-build1.zip'));
      expect(source, contains('(2,475,379 B)'));
      expect(source, contains('aria2-1.37.0.tar.xz'));
      expect(source, contains('release-1.37.0'));
      expect(source, contains('GPL-2.0-or-later'));
      // GPLv2 §3(b)：三年有效的书面要约。
      expect(source, contains('书面要约'));
      expect(source, contains('三年'));
      expect(source, contains('未修改'));
      expect(source, contains('独立进程'));
    });

    test('COPYING 是 GPLv2 全文，LICENSE.OpenSSL 存在', () {
      final copying = File(p.join(dir, 'COPYING'));
      expect(copying.existsSync(), isTrue);
      final text = copying.readAsStringSync();
      expect(copying.lengthSync(), greaterThan(17000),
          reason: 'COPYING 体积不像 GPLv2 全文（官方 18,092 B）');
      expect(text, contains('GNU GENERAL PUBLIC LICENSE'));
      expect(text, contains('Version 2'));
      expect(text, contains('TERMS AND CONDITIONS'));

      final openssl = File(p.join(dir, 'LICENSE.OpenSSL'));
      expect(openssl.existsSync(), isTrue);
      expect(openssl.lengthSync(), greaterThan(1000));
    });

    test('随包 aria2c.exe --version 输出 1.37.0 且启用 BitTorrent', () async {
      final result = await Process.run(
        p.join(dir, 'aria2c.exe'),
        const <String>['--version'],
      );
      final output = '${result.stdout}\n${result.stderr}';
      expect(result.exitCode, 0);
      expect(output, contains('aria2 version 1.37.0'));
      expect(output, contains('BitTorrent'));
    });
  });

  // ---------------------------------------------------------------------------
  // 2. Aria2BinaryProvider：释放 + SHA256 + 版本（注入 fake）
  // ---------------------------------------------------------------------------
  group('Aria2BinaryProvider', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('picakeep_aria2_bin_');
    });

    tearDown(() async {
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    });

    Uint8List fakeExe() =>
        Uint8List.fromList(List<int>.generate(256, (i) => (i * 7) % 256));

    Aria2BinaryProvider provider({
      required Uint8List exeBytes,
      String versionOutput = 'aria2 version 1.37.0\nEnabled Features: BitTorrent',
      List<String>? loads,
    }) {
      final sha = sha256.convert(exeBytes).toString().toUpperCase();
      final source = <String>[
        '名称: aria2',
        '版本: 1.37.0',
        'aria2c.exe 字节数: ${exeBytes.length}',
        'aria2c.exe SHA256: $sha',
        '源码 tag: release-1.37.0',
      ].join('\n');
      return Aria2BinaryProvider(
        dataPathOverride: tmp.path,
        assetLoader: (key) async {
          loads?.add(key);
          if (key.endsWith('SOURCE.txt')) {
            return ByteData.sublistView(
              Uint8List.fromList(utf8.encode(source)),
            );
          }
          return ByteData.sublistView(exeBytes);
        },
        versionRunner: (executable, arguments) async =>
            ProcessResult(1, 0, versionOutput, ''),
      );
    }

    test('释放到 <dataPath>/magnet 并复核 SHA256 与版本', () async {
      final bytes = fakeExe();
      final loads = <String>[];
      final binary = await provider(exeBytes: bytes, loads: loads).ensure();

      final exe = File(p.join(tmp.path, 'magnet', 'aria2c.exe'));
      expect(exe.existsSync(), isTrue, reason: '未释放 aria2c.exe');
      expect(await exe.length(), bytes.length);
      expect(sha256.convert(await exe.readAsBytes()).toString().toUpperCase(),
          sha256.convert(bytes).toString().toUpperCase());
      expect(binary.exePath, exe.path);
      expect(binary.version, '1.37.0');
      expect(loads, contains('third_party/aria2/SOURCE.txt'));
      expect(loads, contains('third_party/aria2/aria2c.exe'));
      // 不允许残留 .tmp 半截文件。
      expect(File('${exe.path}.tmp').existsSync(), isFalse);
    });

    test('已存在且大小符合时不重复从 asset 释放', () async {
      final bytes = fakeExe();
      final loads = <String>[];
      final providerUnderTest = provider(exeBytes: bytes, loads: loads);
      await providerUnderTest.ensure();
      loads.clear();

      await providerUnderTest.ensure();
      expect(
        loads.where((key) => key.endsWith('aria2c.exe')),
        isEmpty,
        reason: '大小一致时不应重新释放',
      );
    });

    test('内容被篡改（大小不变）→ 校验失败异常', () async {
      final bytes = fakeExe();
      final providerUnderTest = provider(exeBytes: bytes);
      await providerUnderTest.ensure();

      // 大小相同、内容不同：不触发重新释放，必须被 SHA256 拦住。
      final tampered = Uint8List.fromList(bytes);
      tampered[0] = (tampered[0] + 1) % 256;
      await File(p.join(tmp.path, 'magnet', 'aria2c.exe')).writeAsBytes(
        tampered,
        flush: true,
      );

      await expectLater(
        providerUnderTest.ensure(),
        throwsA(
          isA<Aria2BinaryException>().having(
            (e) => e.message,
            'message',
            contains('校验失败'),
          ),
        ),
      );
    });

    test('版本不符 → 版本异常', () async {
      await expectLater(
        provider(
          exeBytes: fakeExe(),
          versionOutput: 'aria2 version 1.36.0\nEnabled Features: BitTorrent',
        ).ensure(),
        throwsA(
          isA<Aria2BinaryException>().having(
            (e) => e.message,
            'message',
            contains('版本不符'),
          ),
        ),
      );
    });

    test('SOURCE 清单缺少 SHA256 → 拒绝释放', () async {
      final bytes = fakeExe();
      final bad = Aria2BinaryProvider(
        dataPathOverride: tmp.path,
        assetLoader: (key) async => ByteData.sublistView(
          Uint8List.fromList(utf8.encode('名称: aria2\n版本: 1.37.0\n')),
        ),
        versionRunner: (executable, arguments) async =>
            ProcessResult(1, 0, 'aria2 version 1.37.0', ''),
      );
      await expectLater(
        bad.ensure(),
        throwsA(
          isA<Aria2BinaryException>().having(
            (e) => e.message,
            'message',
            contains('缺少 SHA256'),
          ),
        ),
      );
      expect(File(p.join(tmp.path, 'magnet', 'aria2c.exe')).existsSync(), isFalse,
          reason: '校验信息不全时不应释放二进制');
      expect(bytes, isNotEmpty);
    });
  });

  // ---------------------------------------------------------------------------
  // 3. tellStatus → 快照映射（纯函数）
  // ---------------------------------------------------------------------------
  group('magnetSnapshotFromAria2 状态映射', () {
    MagnetTaskSpec spec({String expectedInfoHash = 'abc'}) => MagnetTaskSpec(
          taskId: 'task-1',
          downloadDirectory: '/tmp/not-used',
          magnetUri: 'magnet:?xt=urn:btih:abc',
          expectedInfoHash: expectedInfoHash,
        );

    test('completedLength == totalLength → completed（不依赖 status=complete）', () {
      final snapshot = magnetSnapshotFromAria2(
        taskId: 'task-1',
        status: _status(total: '1000', completed: '1000', state: 'active'),
        spec: spec(),
      );
      expect(snapshot.state, MagnetEngineState.completed);
      expect(snapshot.totalBytes, 1000);
      expect(snapshot.receivedBytes, 1000);
      expect(snapshot.downloadSpeed, 0, reason: '完成帧应归零下载速度');
      expect(snapshot.errorMessage, isNull);
    });

    test('status=paused → paused', () {
      final snapshot = magnetSnapshotFromAria2(
        taskId: 'task-1',
        status: _status(total: '1000', completed: '100', state: 'paused'),
        spec: spec(),
      );
      expect(snapshot.state, MagnetEngineState.paused);
    });

    test('status=error + errorCode=9 → error 且中文含「磁盘空间」', () {
      final snapshot = magnetSnapshotFromAria2(
        taskId: 'task-1',
        status: _status(
          total: '1000',
          completed: '100',
          state: 'error',
          errorCode: 9,
          errorMessage: 'not enough disk space',
        ),
        spec: spec(),
      );
      expect(snapshot.state, MagnetEngineState.error);
      expect(snapshot.errorMessage, contains('磁盘空间'));
    });

    test('status=removed → cancelled', () {
      final snapshot = magnetSnapshotFromAria2(
        taskId: 'task-1',
        status: _status(total: '1000', completed: '100', state: 'removed'),
        spec: spec(),
      );
      expect(snapshot.state, MagnetEngineState.cancelled);
    });

    test('本地已取消优先于其他状态 → cancelled', () {
      final snapshot = magnetSnapshotFromAria2(
        taskId: 'task-1',
        status: _status(total: '1000', completed: '1000', state: 'active'),
        spec: spec(),
        cancelled: true,
      );
      expect(snapshot.state, MagnetEngineState.cancelled);
    });

    test('status=waiting → downloading，字段逐项等于 map 内字符串数', () {
      final snapshot = magnetSnapshotFromAria2(
        taskId: 'task-1',
        status: _status(
          total: '2048',
          completed: '512',
          upload: '128',
          downloadSpeed: '1024',
          uploadSpeed: '256',
          connections: '7',
          state: 'waiting',
        ),
        spec: spec(),
      );
      expect(snapshot.state, MagnetEngineState.downloading);
      expect(snapshot.totalBytes, 2048);
      expect(snapshot.receivedBytes, 512);
      expect(snapshot.uploadedBytes, 128);
      expect(snapshot.downloadSpeed, 1024);
      expect(snapshot.uploadSpeed, 256);
      expect(snapshot.connectedPeers, 7);
    });

    test('infoHash 与 expectedInfoHash 不符 → error 且不判完成', () {
      final snapshot = magnetSnapshotFromAria2(
        taskId: 'task-1',
        status: _status(
          total: '1000',
          completed: '1000',
          state: 'active',
          infoHash: 'deadbeef',
        ),
        spec: spec(expectedInfoHash: 'abc'),
      );
      expect(snapshot.state, MagnetEngineState.error);
      expect(snapshot.errorMessage, contains('infoHash'));
    });

    test('元数据未就绪（infoHash 为空）不误报 infoHash 错误', () {
      final snapshot = magnetSnapshotFromAria2(
        taskId: 'task-1',
        status: _status(total: '0', completed: '0', state: 'active'),
        spec: spec(expectedInfoHash: 'abc'),
      );
      expect(snapshot.state, MagnetEngineState.downloading);
      expect(snapshot.totalBytes, 0);
    });

    test('未知 status → error（不静默当成功）', () {
      final snapshot = magnetSnapshotFromAria2(
        taskId: 'task-1',
        status: _status(total: '1000', completed: '10', state: 'weird'),
        spec: spec(),
      );
      expect(snapshot.state, MagnetEngineState.error);
      expect(snapshot.errorMessage, contains('未知状态'));
    });
  });

  // ---------------------------------------------------------------------------
  // 4. Aria2Client：结果/错误解析与纯函数
  // ---------------------------------------------------------------------------
  group('Aria2Client 与纯函数', () {
    test('aria2Int 宽松解析字符串/整数/null/坏值', () {
      expect(aria2Int('123'), 123);
      expect(aria2Int(456), 456);
      expect(aria2Int(null), 0);
      expect(aria2Int(''), 0);
      expect(aria2Int('abc'), 0);
      expect(aria2Int(' 78 '), 78);
    });

    test('aria2ErrorMessage 覆盖计划列出的错误码', () {
      expect(aria2ErrorMessage(1, null), contains('未知'));
      expect(aria2ErrorMessage(3, null), contains('未找到'));
      expect(aria2ErrorMessage(6, null), contains('网络'));
      expect(aria2ErrorMessage(9, null), contains('磁盘空间'));
      expect(aria2ErrorMessage(24, null), contains('认证'));
      expect(aria2ErrorMessage(26, null), contains('种子'));
      expect(aria2ErrorMessage(27, null), contains('磁力链接'));
      expect(aria2ErrorMessage(32, null), contains('校验'));
      expect(aria2ErrorMessage(99, 'boom'), contains('boom'));
    });

    test('error 响应 → Aria2RpcException 保留 code/message', () async {
      final fake = _FakeTransport()
        ..responder = (_) => <String, Object?>{
              'error': <String, Object?>{'code': 9, 'message': 'no space'},
            };
      final client = Aria2Client(port: 1, secret: 's', transport: fake.send);
      await expectLater(
        client.tellStatus('gid-1'),
        throwsA(
          isA<Aria2RpcException>()
              .having((e) => e.code, 'code', 9)
              .having((e) => e.message, 'message', 'no space'),
        ),
      );
      client.close();
    });

    test('result 解析：addUri 返回 gid，tellStatus 返回 map', () async {
      final fake = _FakeTransport()
        ..responder = (call) => switch (call.method) {
              'aria2.addUri' => _result('gid-42'),
              'aria2.tellStatus' => _result(<String, Object?>{'gid': 'gid-42'}),
              _ => _result(null),
            };
      final client = Aria2Client(port: 1, secret: 's', transport: fake.send);
      expect(await client.addMagnet('magnet:?xt=urn:btih:abc', {'dir': 'd'}),
          'gid-42');
      expect(await client.tellStatus('gid-42'), containsPair('gid', 'gid-42'));
      client.close();
    });

    test('缺少 result 且无 error → 明确异常', () async {
      final fake = _FakeTransport()..responder = (_) => <String, Object?>{};
      final client = Aria2Client(port: 1, secret: 's', transport: fake.send);
      await expectLater(
        client.getVersion(),
        throwsA(isA<Aria2RpcException>().having((e) => e.code, 'code', -4)),
      );
      client.close();
    });
  });

  // ---------------------------------------------------------------------------
  // 5. start：.torrent 与磁力两条路径
  // ---------------------------------------------------------------------------
  group('start', () {
    late _FakeTransport fake;
    late Directory tmp;
    late List<WindowsMagnetEngine> engines;

    setUp(() async {
      fake = _FakeTransport();
      tmp = await Directory.systemTemp.createTemp('picakeep_aria2_start_');
      engines = <WindowsMagnetEngine>[];
    });

    tearDown(() async {
      for (final engine in engines) {
        await engine.dispose();
      }
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    });

    WindowsMagnetEngine newEngine() {
      final engine = WindowsMagnetEngine(
        transport: fake.send,
        platformProbe: () => true,
        pollInterval: const Duration(hours: 1),
      );
      engines.add(engine);
      return engine;
    }

    test('.torrent 路径调用 aria2.addTorrent，base64 解码等于输入字节', () async {
      fake.responder = (call) => switch (call.method) {
            'aria2.addTorrent' => _result('gid-torrent'),
            'aria2.tellStatus' => _result(_status(total: '10', completed: '0')),
            _ => _result(null),
          };
      final engine = newEngine();
      final bytes = Uint8List.fromList(<int>[1, 2, 3, 4, 5, 6, 7]);

      await engine.start(MagnetTaskSpec(
        taskId: 'torrent-task',
        downloadDirectory: tmp.path,
        magnetUri: 'magnet:?xt=urn:btih:abc',
        expectedInfoHash: 'abc',
        torrentBytes: bytes,
      ));

      expect(fake.countOf('aria2.addTorrent'), 1);
      expect(fake.countOf('aria2.addUri'), 0);
      final call = fake.firstCall('aria2.addTorrent')!;
      expect(base64Decode(call.params[0]! as String), bytes,
          reason: '传过去的 base64 必须等于原始 torrent 字节');
      final options = call.params[2]! as Map;
      expect(options['dir'], tmp.path);
    });

    test('磁力路径调用 aria2.addUri，options 含 dir', () async {
      fake.responder = (call) => switch (call.method) {
            'aria2.addUri' => _result('gid-magnet'),
            'aria2.tellStatus' => _result(_status(total: '10', completed: '0')),
            _ => _result(null),
          };
      final engine = newEngine();
      const uri = 'magnet:?xt=urn:btih:abc&dn=x';

      await engine.start(MagnetTaskSpec(
        taskId: 'magnet-task',
        downloadDirectory: tmp.path,
        magnetUri: uri,
        expectedInfoHash: 'abc',
      ));

      expect(fake.countOf('aria2.addUri'), 1);
      expect(fake.countOf('aria2.addTorrent'), 0);
      final call = fake.firstCall('aria2.addUri')!;
      expect(call.params[0], <String>[uri]);
      final options = call.params[1]! as Map;
      expect(options['dir'], tmp.path);
    });

    test('start 缺少 taskId → ArgumentError', () async {
      final engine = newEngine();
      await expectLater(
        engine.start(const MagnetTaskSpec(
          taskId: '  ',
          downloadDirectory: '/tmp/x',
          magnetUri: 'magnet:?xt=urn:btih:abc',
          expectedInfoHash: 'abc',
        )),
        throwsArgumentError,
      );
    });
  });

  // ---------------------------------------------------------------------------
  // 6. 生命周期：pause / resume / cancel / dispose
  // ---------------------------------------------------------------------------
  group('生命周期', () {
    late _FakeTransport fake;
    late Directory tmp;
    late WindowsMagnetEngine engine;
    late Stream<MagnetEngineSnapshot> taskStream;

    setUp(() async {
      fake = _FakeTransport();
      tmp = await Directory.systemTemp.createTemp('picakeep_aria2_life_');
      fake.responder = (call) => switch (call.method) {
            'aria2.addUri' => _result('gid-1'),
            'aria2.tellStatus' =>
              _result(_status(total: '1000', completed: '100')),
            _ => _result(null),
          };
      engine = WindowsMagnetEngine(
        transport: fake.send,
        platformProbe: () => true,
        pollInterval: const Duration(hours: 1),
      );
      taskStream = await engine.start(MagnetTaskSpec(
        taskId: 'life',
        downloadDirectory: tmp.path,
        magnetUri: 'magnet:?xt=urn:btih:abc',
        expectedInfoHash: '',
      ));
      fake.calls.clear();
    });

    tearDown(() async {
      await engine.dispose();
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    });

    test('pause 只发 aria2.pause', () async {
      await engine.pause('life');
      expect(fake.methods, <String>['aria2.pause']);
    });

    test('resume 只发 aria2.unpause', () async {
      await engine.resume('life');
      expect(fake.methods, <String>['aria2.unpause']);
    });

    test('pause/resume 对未知任务 no-op', () async {
      await engine.pause('nope');
      await engine.resume('nope');
      expect(fake.calls, isEmpty);
    });

    test('cancel 先 remove 再 removeDownloadResult，流发 cancelled 后 done', () async {
      final eventsFuture = taskStream.toList();
      await Future<void>.delayed(Duration.zero);
      await engine.cancel('life');
      final events = await eventsFuture;

      expect(events.last.state, MagnetEngineState.cancelled);
      expect(fake.countOf('aria2.remove'), 1);
      expect(fake.countOf('aria2.removeDownloadResult'), 1);
      final removeIndex = fake.methods.indexOf('aria2.remove');
      final cleanupIndex = fake.methods.indexOf('aria2.removeDownloadResult');
      expect(removeIndex, lessThan(cleanupIndex),
          reason: '必须先 remove 再清理结果记录');
    });

    test('cancel 对未知任务 no-op', () async {
      await engine.cancel('nope');
      expect(fake.calls, isEmpty);
    });

    test('dispose 发 aria2.shutdown', () async {
      await engine.dispose();
      expect(fake.has('aria2.shutdown'), isTrue);
      // dispose 之后再 start 必须抛 StateError（80 契约）。
      await expectLater(
        engine.start(MagnetTaskSpec(
          taskId: 'after',
          downloadDirectory: tmp.path,
          magnetUri: 'magnet:?xt=urn:btih:abc',
          expectedInfoHash: '',
        )),
        throwsStateError,
      );
    });
  });

  // ---------------------------------------------------------------------------
  // 7. isAvailable 三条分支
  // ---------------------------------------------------------------------------
  group('isAvailable', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('picakeep_aria2_avail_');
    });

    tearDown(() async {
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    });

    test('platformProbe=false → false 且原因明确', () async {
      final engine = WindowsMagnetEngine(
        transport: _FakeTransport().send,
        platformProbe: () => false,
      );
      expect(await engine.isAvailable(), isFalse);
      expect(engine.lastUnavailableReason, contains('非 Windows'));
      await engine.dispose();
    });

    test('binary 确保失败 → false 且 lastUnavailableReason 非空', () async {
      final provider = Aria2BinaryProvider(
        dataPathOverride: tmp.path,
        assetLoader: (key) async => throw StateError('asset missing'),
        versionRunner: (executable, arguments) async =>
            ProcessResult(1, 0, 'aria2 version 1.37.0', ''),
      );
      final engine = WindowsMagnetEngine(
        transport: _FakeTransport().send,
        binaryProvider: provider,
        platformProbe: () => true,
      );
      expect(await engine.isAvailable(), isFalse);
      expect(engine.lastUnavailableReason, isNotNull);
      expect(engine.lastUnavailableReason, isNotEmpty);
      await engine.dispose();
    });

    test('平台与二进制都正常 → true', () async {
      final bytes = Uint8List.fromList(List<int>.generate(64, (i) => i));
      final sha = sha256.convert(bytes).toString().toUpperCase();
      final provider = Aria2BinaryProvider(
        dataPathOverride: tmp.path,
        assetLoader: (key) async => key.endsWith('SOURCE.txt')
            ? ByteData.sublistView(Uint8List.fromList(utf8.encode(
                'aria2c.exe 字节数: ${bytes.length}\n'
                'aria2c.exe SHA256: $sha\n',
              )))
            : ByteData.sublistView(bytes),
        versionRunner: (executable, arguments) async =>
            ProcessResult(1, 0, 'aria2 version 1.37.0', ''),
      );
      final engine = WindowsMagnetEngine(
        transport: _FakeTransport().send,
        binaryProvider: provider,
        platformProbe: () => true,
      );
      expect(await engine.isAvailable(), isTrue);
      expect(engine.lastUnavailableReason, isNull);
      await engine.dispose();
    });
  });

  // ---------------------------------------------------------------------------
  // 8. 完成停做种 / 终态后停止轮询 / taskId 幂等
  // ---------------------------------------------------------------------------
  group('完成语义与幂等', () {
    late _FakeTransport fake;
    late Directory tmp;
    late List<WindowsMagnetEngine> engines;

    setUp(() async {
      fake = _FakeTransport();
      tmp = await Directory.systemTemp.createTemp('picakeep_aria2_done_');
      engines = <WindowsMagnetEngine>[];
    });

    tearDown(() async {
      for (final engine in engines) {
        await engine.dispose();
      }
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    });

    WindowsMagnetEngine newEngine() {
      final engine = WindowsMagnetEngine(
        transport: fake.send,
        platformProbe: () => true,
        pollInterval: const Duration(hours: 1),
      );
      engines.add(engine);
      return engine;
    }

    MagnetTaskSpec spec({bool stopSeeding = true, String id = 'done'}) =>
        MagnetTaskSpec(
          taskId: id,
          downloadDirectory: tmp.path,
          magnetUri: 'magnet:?xt=urn:btih:abc',
          expectedInfoHash: '',
          stopSeedingAfterComplete: stopSeeding,
        );

    test('stopSeedingAfterComplete=true：完成帧后 transport 收到 aria2.pause', () async {
      var statusCalls = 0;
      fake.responder = (call) => switch (call.method) {
            'aria2.addUri' => _result('gid-done'),
            'aria2.tellStatus' => _result(() {
                statusCalls += 1;
                return _status(
                  total: '1000',
                  completed: statusCalls >= 2 ? '1000' : '400',
                );
              }()),
            _ => _result(null),
          };
      final engine = newEngine();
      final stream = await engine.start(spec());
      final events = <MagnetEngineSnapshot>[];
      final done = Completer<void>();
      stream.listen(events.add, onDone: done.complete);
      await Future<void>.delayed(Duration.zero);
      await engine.pollNow();
      await Future<void>.delayed(Duration.zero);

      expect(events.last.state, MagnetEngineState.completed);
      expect(fake.countOf('aria2.pause'), 1,
          reason: 'stopSeedingAfterComplete=true 必须在完成后 pause 一次');
      await done.future;
    });

    test('stopSeedingAfterComplete=false：完成后不发 aria2.pause', () async {
      var statusCalls = 0;
      fake.responder = (call) => switch (call.method) {
            'aria2.addUri' => _result('gid-done'),
            'aria2.tellStatus' => _result(() {
                statusCalls += 1;
                return _status(
                  total: '1000',
                  completed: statusCalls >= 2 ? '1000' : '400',
                );
              }()),
            _ => _result(null),
          };
      final engine = newEngine();
      final stream = await engine.start(spec(stopSeeding: false));
      final events = <MagnetEngineSnapshot>[];
      stream.listen(events.add);
      await Future<void>.delayed(Duration.zero);
      await engine.pollNow();
      await Future<void>.delayed(Duration.zero);

      expect(events.last.state, MagnetEngineState.completed);
      expect(fake.countOf('aria2.pause'), 0,
          reason: 'stopSeedingAfterComplete=false 时不应主动 pause');
    });

    test('终态后 pollNow 不再发 tellStatus', () async {
      fake.responder = (call) => switch (call.method) {
            'aria2.addUri' => _result('gid-done'),
            'aria2.tellStatus' => _result(
                _status(total: '10', completed: '10'),
              ),
            _ => _result(null),
          };
      final engine = newEngine();
      final stream = await engine.start(spec());
      stream.listen((_) {});
      await Future<void>.delayed(Duration.zero);
      await engine.pollNow();
      await Future<void>.delayed(Duration.zero);
      final before = fake.countOf('aria2.tellStatus');
      await engine.pollNow();
      expect(fake.countOf('aria2.tellStatus'), before,
          reason: '终态后 controller 已关闭，不应继续 tellStatus');
    });

    test('运行中重复 start：addUri 1 次、unpause 0 次、返回同一流', () async {
      fake.responder = (call) => switch (call.method) {
            'aria2.addUri' => _result('gid-run'),
            'aria2.tellStatus' =>
              _result(_status(total: '1000', completed: '100')),
            _ => _result(null),
          };
      final engine = newEngine();
      final first = await engine.start(spec(id: 'run'));
      final second = await engine.start(spec(id: 'run'));

      expect(fake.countOf('aria2.addUri'), 1);
      expect(fake.countOf('aria2.unpause'), 0);
      // Dart 的 controller.stream 每次 getter 返回新包装，身份不保证相同；
      // 用行为断言：第二个流仍能收到同一任务的首帧（同一个 controller）。
      final snapshot = await second.first.timeout(const Duration(seconds: 2));
      expect(snapshot.taskId, 'run');
      expect(first, isNotNull);
    });

    test('已暂停重复 start：addUri 仍 1 次、unpause 1 次', () async {
      var state = 'active';
      fake.responder = (call) => switch (call.method) {
            'aria2.addUri' => _result('gid-paused'),
            'aria2.tellStatus' => _result(
                _status(total: '1000', completed: '100', state: state),
              ),
            _ => _result(null),
          };
      final engine = newEngine();
      final first = await engine.start(spec(id: 'paused'));
      state = 'paused';
      await engine.pollNow();
      final second = await engine.start(spec(id: 'paused'));

      expect(fake.countOf('aria2.addUri'), 1,
          reason: '暂停态 start 不得重复 add');
      expect(fake.countOf('aria2.unpause'), 1);
      final snapshot = await second.first.timeout(const Duration(seconds: 2));
      expect(snapshot.taskId, 'paused');
      expect(first, isNotNull);
    });

    test('终态后 start：清理结果记录 ≥1 次并重新 add', () async {
      var completed = false;
      fake.responder = (call) => switch (call.method) {
            'aria2.addUri' => _result('gid-${fake.countOf('aria2.addUri')}'),
            'aria2.tellStatus' => _result(completed
                ? _status(total: '10', completed: '10')
                : _status(total: '10', completed: '1')),
            _ => _result(null),
          };
      final engine = newEngine();
      final first = await engine.start(spec(id: 'restart'));
      final events = <MagnetEngineSnapshot>[];
      first.listen(events.add);
      await Future<void>.delayed(Duration.zero);
      completed = true;
      await engine.pollNow();
      await Future<void>.delayed(Duration.zero);
      expect(events.last.state, MagnetEngineState.completed);

      await engine.start(spec(id: 'restart'));
      expect(fake.countOf('aria2.removeDownloadResult'), greaterThanOrEqualTo(1));
      expect(fake.countOf('aria2.addUri'), 2,
          reason: '终态后重新 start 必须重新 add 一次且仅一次');
    });

    test('暂停取消订阅后再 start：新流可再次 listen（回归：Stream 已被监听）', () async {
      var state = 'active';
      fake.responder = (call) => switch (call.method) {
            'aria2.addUri' => _result('gid-relisten'),
            'aria2.tellStatus' => _result(
                _status(total: '1000', completed: '100', state: state),
              ),
            _ => _result(null),
          };
      final engine = newEngine();
      final first = await engine.start(spec(id: 'relisten'));
      final firstEvents = <MagnetEngineSnapshot>[];
      final subscription = first.listen(firstEvents.add);
      await Future<void>.delayed(Duration.zero);
      // 模拟暂停：83 的 await-for 退出时会取消订阅；单订阅流此后不能再 listen。
      await subscription.cancel();
      state = 'paused';
      await engine.pollNow();

      final second = await engine.start(spec(id: 'relisten'));
      final secondEvents = <MagnetEngineSnapshot>[];
      second.listen(secondEvents.add);
      await Future<void>.delayed(Duration.zero);
      expect(secondEvents, isNotEmpty, reason: '新流必须能收到首帧');
      expect(fake.countOf('aria2.addUri'), 1, reason: '恢复不得重复 add');
    });
  });
}

// -----------------------------------------------------------------------------
// 测试替身与辅助
// -----------------------------------------------------------------------------

class _Call {
  _Call(this.method, this.params);

  final String method;
  final List<Object?> params;
}

class _FakeTransport {
  final List<_Call> calls = <_Call>[];

  Map<String, Object?> Function(_Call call)? responder;

  Future<Map<String, Object?>> send(
    String method,
    List<Object?> params,
  ) async {
    final call = _Call(method, params);
    calls.add(call);
    final response = responder?.call(call);
    if (response != null) {
      return response;
    }
    return _result(null);
  }

  List<String> get methods => calls.map((call) => call.method).toList();

  bool has(String method) => calls.any((call) => call.method == method);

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

Map<String, Object?> _result(Object? value) =>
    <String, Object?>{'result': value};

Map<String, Object?> _status({
  String state = 'active',
  Object? total = '0',
  Object? completed = '0',
  Object? upload = '0',
  Object? downloadSpeed = '0',
  Object? uploadSpeed = '0',
  Object? connections = '0',
  String infoHash = '',
  int errorCode = 0,
  String? errorMessage,
}) =>
    <String, Object?>{
      'gid': 'gid',
      'status': state,
      'totalLength': total,
      'completedLength': completed,
      'uploadLength': upload,
      'downloadSpeed': downloadSpeed,
      'uploadSpeed': uploadSpeed,
      'connections': connections,
      'infoHash': infoHash,
      'errorCode': errorCode,
      'errorMessage': errorMessage ?? '',
      'dir': '',
      'files': <Object?>[],
    };
