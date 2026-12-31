import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _index = readerImagePipelineSettingIndex;

/// 当前布局夹具：补上 226 版本章（18 计划后 227 + 空章会被冷读/导入判成阻断态）。
List<String> currentLayout(List<Object?> values) {
  final stamped = List<String>.from(values.map((e) => e.toString()));
  stamped[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return stamped;
}
const _device = ReaderImagePipelineSettings(
  comic: ReaderDisplayMode.previewFirst,
  largeImagePolicy: ReaderLargeImagePolicy.strictOriginal,
  legacyComic: 'device-comic',
  legacyIllust: 'device-illust',
);
const _incoming = ReaderImagePipelineSettings(
  illust: ReaderDisplayMode.previewFirst,
  legacyComic: 'backup-comic',
  legacyIllust: 'backup-illust',
);

String withoutPolicy(ReaderImagePipelineSettings config) {
  final data = jsonDecode(config.encode()) as Map<String, dynamic>;
  data.remove('largeImagePolicy');
  return jsonEncode(data);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('reader-policy-057-');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
    await Directory(App.cachePath).create();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SettingsCommitCoordinator.debugResetAllPathState();
    final file = File('${root.path}/settings');
    if (await file.exists()) {
      expect(file.parent.path, root.path);
      await file.delete();
    }
    // 迁移用例会写迁移备份：残留会让下一例的同名备份校验按 §6.8 判成
    // 「内容与本次迁移源不一致」并阻断（同目录 tmp 一并清）。
    for (final entry in await Directory(root.path).list().toList()) {
      if (entry is File &&
          (entry.path.contains('settings.pre-layout') ||
              entry.path.endsWith('settings.tmp'))) {
        await entry.delete();
      }
    }
  });

  tearDown(() {
    SettingsCommitCoordinator.debugResetAllPathState();
  });

  tearDownAll(() async {
    expect(root.path.split(Platform.pathSeparator).last,
        startsWith('reader-policy-057-'));
    await root.delete(recursive: true);
  });

  ReaderImagePipelineSettings config(Appdata data) =>
      ReaderImagePipelineSettings.tryParse(data.settings[_index])!;

  Future<void> expectPersisted(Appdata data) async {
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList('settings')![_index], data.settings[_index]);
    final disk = jsonDecode(await File('${root.path}/settings').readAsString());
    expect(disk[_index], data.settings[_index]);
    final restarted = Appdata();
    await restarted.readSettings(prefs);
    expect(restarted.settings[_index], data.settings[_index]);
  }

  Future<void> importBackup(Appdata data, List<String> values) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('settings');
    final previous = data.settings[_index];
    expect(
        data.readDataFromJson(jsonDecode(jsonEncode({
          'settings': values,
          'firstUse': List.of(data.firstUse),
          'blockingKeywords': <String>[],
          'favoriteTags': <String>[],
        })) as Map<String, dynamic>),
        isTrue);
    // readDataFromJson owns an asynchronous writeData call; wait for its actual
    // preferences publication before reading the file or deleting the fixture.
    final expected = data.settings[_index];
    expect(expected, isNot(previous), reason: '备份必须实际改变设备上的阅读设置');
    for (var i = 0; i < 100; i++) {
      if (prefs.getStringList('settings')?[_index] == expected) break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await expectPersisted(data);
  }

  for (final disk in [false, true]) {
    for (final policy in ['missing', 'invalid', 'strictOriginal']) {
      test(
          'startup ${disk ? 'file' : 'prefs'} $policy preserves modes and facts',
          () async {
        final data = Appdata();
        final raw = jsonDecode(_device.encode()) as Map<String, dynamic>;
        if (policy == 'missing') {
          raw.remove('largeImagePolicy');
        } else {
          raw['largeImagePolicy'] = policy;
        }
        final values = currentLayout(List.of(data.settings)..[_index] = jsonEncode(raw));
        if (disk) {
          await File('${root.path}/settings').writeAsString(jsonEncode(values));
        } else {
          SharedPreferences.setMockInitialValues({'settings': values});
        }
        await data.readSettings(await SharedPreferences.getInstance());
        expect(config(data).comic, _device.comic);
        expect(config(data).illust, _device.illust);
        expect(config(data).legacyComic, _device.legacyComic);
        expect(config(data).legacyIllust, _device.legacyIllust);
        // Single-track reader: every stored tier, including a missing or invalid
        // field, is forced to the only pipeline that still exists.
        expect(
            config(data).largeImagePolicy,
            ReaderLargeImagePolicy.strictOriginal);
        // A migrated startup must publish by itself, not rely on a later save.
        if (policy != 'strictOriginal') await expectPersisted(data);
        await data.updateSettings(false);
        await expectPersisted(data);
      });
    }
  }

  test('save normalizes a missing or invalid policy to strictOriginal',
      () async {
    final data = Appdata();
    // live 版本章与当前布局一致，否则普通写盘会落成「227 + 空章」阻断态。
    data.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    for (final raw in [
      withoutPolicy(_device),
      jsonEncode({...jsonDecode(_device.encode()), 'largeImagePolicy': []}),
    ]) {
      data.settings[_index] = raw;
      await data.updateSettings(false);
      expect(
          config(data).encode(),
          _device
              .withLargeImagePolicy(ReaderLargeImagePolicy.strictOriginal)
              .encode());
      await expectPersisted(data);
    }
  });

  for (final length in [0, 10, 159, 160, 165]) {
    test('short startup and save array $length get the single original policy',
        () async {
      final values = Appdata().settings.take(length).toList();
      SharedPreferences.setMockInitialValues({'settings': values});
      final started = Appdata();
      await started.readSettings(await SharedPreferences.getInstance());
      expect(
          config(started).largeImagePolicy,
          ReaderLargeImagePolicy.strictOriginal);
      // 保存侧沿用冷读后的当前布局数组（含版本章），否则短数组补齐写盘会落成
      // 「227 + 空章」，下一次冷读被阻断。
      final saving = Appdata()..settings = List.of(started.settings);
      await saving.updateSettings(false);
      expect(
          config(saving).largeImagePolicy,
          ReaderLargeImagePolicy.strictOriginal);
      await expectPersisted(saving);
    });
  }

  test(
      'old schema2 backup restores backup modes and lands on the single '
      'original policy', () async {
    final data = Appdata()..settings[_index] = _device.encode();
    final values = currentLayout(
        List.of(data.settings)..[_index] = withoutPolicy(_incoming));
    await importBackup(data, values);
    expect(
        config(data).encode(),
        _incoming
            .withLargeImagePolicy(ReaderLargeImagePolicy.strictOriginal)
            .encode());
  });

  for (final policy in ['safeWhole', 'strictOriginal', 'invalid']) {
    test('backup with explicit $policy normalizes to the single original '
        'policy', () async {
      final data = Appdata()..settings[_index] = _device.encode();
      final values = currentLayout(List.of(data.settings)
        ..[_index] = jsonEncode({
          ...jsonDecode(_incoming.encode()),
          'largeImagePolicy': policy,
        }));
      await importBackup(data, values);
      expect(
          config(data).encode(),
          _incoming
              .withLargeImagePolicy(ReaderLargeImagePolicy.strictOriginal)
              .encode());
    });
  }

  test('old backup without entire reader slot is rejected by S6 guard and keeps '
      'complete current reader config', () async {
    // 18 计划 S6：`readDataFromJson` 只接受「227 项 + 226 当前章」；旧长度
    // 备份（此例 160 项）一律 return false 且不改 live —— 旧的「短包保留本机
    // 配置」语义已由该守卫取代（映射路径只属于 readSettings / 导入导出）。
    final data = Appdata()..settings[_index] = _device.encode();
    final before = List.of(data.settings);
    final prefs = await SharedPreferences.getInstance();
    final ok = data.readDataFromJson(jsonDecode(jsonEncode({
      'settings': data.settings.take(160).toList(),
      'firstUse': List.of(data.firstUse),
      'blockingKeywords': <String>[],
      'favoriteTags': <String>[],
    })) as Map<String, dynamic>);
    expect(ok, isFalse, reason: 'S6：旧长度输入必须被拒绝，不得猜布局');
    expect(data.settings, before);
    expect(prefs.getStringList('settings'), isNull);
    expect(config(data).encode(), _device.encode());
  });

  test(
      'old backup without valid current policy forces the single original '
      'policy', () async {
    final data = Appdata()..settings[_index] = 'invalid';
    final values = currentLayout(
        List.of(data.settings)..[_index] = withoutPolicy(_incoming));
    await importBackup(data, values);
    expect(
        config(data).encode(),
        _incoming
            .withLargeImagePolicy(ReaderLargeImagePolicy.strictOriginal)
            .encode());
  });

  test('shared setter merges latest modes and persisted backup roundtrip',
      () async {
    final data = Appdata()..settings[_index] = _incoming.encode();
    data.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    await data.setReaderLargeImagePolicy(ReaderLargeImagePolicy.strictOriginal);
    expect(
        config(data).encode(),
        _incoming
            .withLargeImagePolicy(ReaderLargeImagePolicy.strictOriginal)
            .encode());
    await expectPersisted(data);
    final backup =
        jsonDecode(jsonEncode(data.toJson())) as Map<String, dynamic>;
    // 恢复前先持久化不同的设备值，避免原备份与磁盘相同而走无变化分支。
    data.settings[_index] = _device.encode();
    await data.updateSettings(false);
    await expectPersisted(data);
    final restored = Appdata();
    await restored.readSettings(await SharedPreferences.getInstance());
    await importBackup(restored, List<String>.from(backup['settings']));
    expect(config(restored).encode(), backup['settings'][_index]);
  });
}
