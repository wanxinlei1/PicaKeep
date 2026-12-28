/// 06 S1 · `SettingsCommitCoordinator` 的协议级测试。
///
/// ## 为什么这些用例必须用真实文件
///
/// 本协调器要解决的正是"两个介质（settings 文件 / SharedPreferences）不可能天然
/// 原子"这个问题。用内存 fake 替掉文件，等于把被测的那一层换成永远成功的实现，
/// 崩溃窗口就无从验证。所以这里：
///
/// * 设置文件用 **`Directory.systemTemp` 下的真实文件**（真实 `rename`、真实
///   `flush`、真实文件锁行为）；
/// * 故障注入走 [SettingsCommitFileOps] 的**包装实现**：默认把调用原样转给真实
///   IO，只在指定条件（某个阶段、某个路径）制造真实异常或"把目标换成目录"这类
///   真实可复现的失败；
/// * prefs 用真实的 `InMemorySharedPreferencesStore` 并注入"某次 setValue 返回
///   false"（这就是 SharedPreferences 在平台层失败时的真实表现）；
/// * "进程被杀死"用 [SettingsCommitSimulatedCrash] + `debugResetAllPathState()`
///   模拟：记录留在盘上、内存状态清空，等价于重启后第一次冷读。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// 真实 IO + 可编排的故障。
class _FaultyFileOps implements SettingsCommitFileOps {
  _FaultyFileOps(this.root);

  final Directory root;
  final _real = const IoSettingsCommitFileOps();

  /// 命中这些阶段的调用会抛真实 IO 异常（模拟磁盘写失败）。
  final Set<SettingsCommitStage> failStages = <SettingsCommitStage>{};

  /// 命中这些阶段会抛 [SettingsCommitSimulatedCrash]（模拟进程死亡，不回滚）。
  final Set<SettingsCommitStage> crashStages = <SettingsCommitStage>{};

  /// 在现有 settings 文件的位置尝试创建目录，让真实 IO 抛错。
  bool breakReplaceTarget = false;

  /// 命中这些后缀的 delete 会抛真实 IO 异常（模拟清理记录失败）。
  final Set<String> failDeleteSuffixes = <String>{};

  /// 第 N 次替换 pending.json 时崩溃（1=prepare 记录，2=commit 决定）。
  int? crashAtPendingReplaceIndex;
  int? failBeforePendingReplaceIndex;
  int? failAfterPendingReplaceIndex;
  Future<void> Function(String path)? afterPendingReplace;
  int pendingReplaceCount = 0;

  /// 记录真实发生的写/替换次数，用来断言"失败时零写入"。
  final List<String> replaceCalls = <String>[];
  final List<String> writeCalls = <String>[];

  void _maybeFault(SettingsCommitStage stage) {
    if (crashStages.contains(stage)) {
      throw SettingsCommitSimulatedCrash(stage);
    }
    if (failStages.contains(stage)) {
      throw const FileSystemException('injected disk failure', 'settings');
    }
  }

  @override
  Future<bool> exists(String path) => _real.exists(path);

  @override
  Future<String?> readString(String path) => _real.readString(path);

  @override
  Future<void> writeString(String path, String content) async {
    writeCalls.add(path);
    if (path.endsWith('pending.json.tmp')) {
      _maybeFault(SettingsCommitStage.prepareWriting);
    }
    if (path.endsWith('settings.tmp')) {
      _maybeFault(SettingsCommitStage.beforeDiskReplace);
    }
    await _real.writeString(path, content);
  }

  @override
  Future<void> replaceFile({required String from, required String to}) async {
    replaceCalls.add(to);
    if (to.endsWith('settings')) {
      _maybeFault(SettingsCommitStage.beforeDiskReplace);
      if (breakReplaceTarget) {
        // 文件已占据此路径，创建目录会抛 FileSystemException，原文件保留。
        await Directory(to).create(recursive: true);
      }
      await _real.replaceFile(from: from, to: to);
      _maybeFault(SettingsCommitStage.afterDiskReplace);
      return;
    }
    if (to.endsWith('pending.json')) {
      // 按物理替换次数注入，不把第一次 prepare rename 错当成 commit 决定。
      if (pendingReplaceCount + 1 == failBeforePendingReplaceIndex) {
        throw FileSystemException('injected before pending replace', to);
      }
      await _real.replaceFile(from: from, to: to);
      pendingReplaceCount++;
      final afterReplace = afterPendingReplace;
      if (afterReplace != null) await afterReplace(to);
      if (pendingReplaceCount == failAfterPendingReplaceIndex) {
        throw FileSystemException('injected after pending replace', to);
      }
      if (pendingReplaceCount == crashAtPendingReplaceIndex) {
        throw const SettingsCommitSimulatedCrash(
            SettingsCommitStage.afterCommitDecision);
      }
      return;
    }
    await _real.replaceFile(from: from, to: to);
  }

  @override
  Future<void> delete(String path) async {
    for (final suffix in failDeleteSuffixes) {
      if (path.endsWith(suffix)) {
        throw FileSystemException('injected delete failure', path);
      }
    }
    await _real.delete(path);
  }

  @override
  Future<void> ensureDirectory(String path) => _real.ensureDirectory(path);
}

/// 让指定键的 `setValue` 返回 false（真实平台失败的表现）。
class _FailSettingsPrefsStore extends InMemorySharedPreferencesStore {
  _FailSettingsPrefsStore() : super.empty();

  int remainingFailures = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key == 'flutter.settings' && remainingFailures > 0) {
      remainingFailures--;
      return false;
    }
    return super.setValue(valueType, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String settingsPath;
  late List<String> live;
  final previousStore = SharedPreferencesStorePlatform.instance;
  late _FailSettingsPrefsStore prefsStore;

  // 18 计划真映射后的标签族槽位最高到 183（模板 180 / 长期 181 / 初始化 182 /
  // 补装版本 183）。夹具必须覆盖到 183，否则标签受保护提交会越界。
  final defaults = <String>[for (var i = 0; i < 184; i++) '$i'];

  SettingsCommitCoordinator build(
    _FaultyFileOps ops, {
    void Function(SettingsCommitStage stage)? onStage,
  }) {
    return SettingsCommitCoordinator(
      settingsPath: () => settingsPath,
      readLiveSettings: () => live,
      defaultsProvider: () => defaults,
      fileOps: ops,
      onStage: onStage,
    );
  }

  Future<List<String>> readDisk() async {
    final file = File(settingsPath);
    if (!await file.exists()) return const <String>[];
    return (jsonDecode(await file.readAsString()) as List)
        .map((item) => item.toString())
        .toList();
  }

  Future<void> writeDisk(List<String> values) async {
    await File(settingsPath).parent.create(recursive: true);
    await File(settingsPath).writeAsString(jsonEncode(values), flush: true);
  }

  Future<List<String>> readPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList('settings') ?? const <String>[];
  }

  Future<String?> readPendingRaw() async {
    final file =
        File('${File(settingsPath).parent.path}/settings_commit/pending.json');
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  Map<String, dynamic> decodePending(String raw) =>
      jsonDecode(raw) as Map<String, dynamic>;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pk_settings_commit_');
    settingsPath = '${root.path}${Platform.pathSeparator}settings';
  });

  setUp(() async {
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
    prefsStore = _FailSettingsPrefsStore();
    SharedPreferencesStorePlatform.instance = prefsStore;
    live = List<String>.of(defaults);
    await File(settingsPath).parent.create(recursive: true);
    await writeDisk(defaults);
    await (await SharedPreferences.getInstance())
        .setStringList('settings', defaults);
    // 清掉上一个用例可能留下的 pending 记录目录。
    final pendingDir =
        Directory('${File(settingsPath).parent.path}/settings_commit');
    if (await pendingDir.exists()) await pendingDir.delete(recursive: true);
  });

  tearDownAll(() async {
    await build(_FaultyFileOps(root)).settle();
    SettingsCommitCoordinator.debugResetAllPathState();
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = previousStore;
    if (await root.exists()) await root.delete(recursive: true);
  });

  group('普通补丁：合并最新权威、只写自己的槽', () {
    test('补丁与磁盘最新权威合并，不覆盖别人已提交的字段', () async {
      // 盘上已有"别人"提交的 170/171；live 是**旧**快照（不含这两项）。
      final disk = List<String>.of(defaults);
      disk[170] = 'peer-committed';
      disk[171] = 'peer-source';
      await writeDisk(disk);
      live = List<String>.of(defaults)..[1] = 'stale';

      final beforePublish = live;
      final coordinator = build(
        _FaultyFileOps(root),
        onStage: (stage) {
          if (stage == SettingsCommitStage.beforePublishLive) {
            live = List<String>.of(live)..[170] = 'newer-live';
          }
        },
      );
      await coordinator.commitPatch({1: 'ld'}, reason: 'test');

      final after = await readDisk();
      expect(after[1], 'ld', reason: '本次补丁必须落盘');
      expect(after[170], 'peer-committed', reason: '别人的成功写不能被旧快照回滚');
      expect(after[171], 'peer-source');
      expect(await readPrefs(), after, reason: 'prefs 必须镜像同一份权威');
      expect(live[1], 'ld', reason: '成功后发布 live');
      expect(live[170], 'newer-live', reason: '只发布变化槽，不抹掉晚到的 live 修改');
      expect(live, isNot(same(beforePublish)), reason: '读取当前列表，兼容列表替换');
      expect(beforePublish[1], 'stale', reason: '旧列表引用不能收到后续发布');
    });

    test('受保护三槽：普通补丁直接 ArgumentError，且零写入', () async {
      final ops = _FaultyFileOps(root);
      final coordinator = build(ops);
      for (final slot in settingsProtectedTagSlots) {
        await expectLater(
          coordinator.commitPatch({slot: 'hacked'}),
          throwsA(isA<ArgumentError>()),
        );
      }
      expect(ops.writeCalls, isEmpty);
      expect(ops.replaceCalls, isEmpty);
      expect(await readDisk(), defaults);
    });

    test('normalizeMerged 改写受保护三槽 → ArgumentError 且零 disk/prefs/live 变更',
        () async {
      final ops = _FaultyFileOps(root);
      final coordinator = build(ops);
      final beforePrefs = await readPrefs();
      final beforeLive = List<String>.of(live);

      for (final slot in settingsProtectedTagSlots) {
        await expectLater(
          coordinator.commitPatch(
            {1: 'vd'},
            reason: 'maliciousNormalize',
            normalizeMerged: (merged) => merged[slot] = 'hacked',
          ),
          throwsA(isA<ArgumentError>()),
        );
      }

      expect(await readDisk(), defaults, reason: '写盘前就必须失败');
      expect(await readPrefs(), beforePrefs, reason: 'prefs 一个字节都不能动');
      expect(live, beforeLive, reason: 'live 不能发布半成品');
      expect(ops.writeCalls, isEmpty);
      expect(ops.replaceCalls, isEmpty);
    });

    test('normalizeMerged 重复赋同值无害，照常提交', () async {
      final disk = List<String>.of(defaults);
      disk[settingsPromptTemplatesSlot] = '["existing"]';
      disk[settingsPromptTemplatesInitializedSlot] = '1';
      disk[settingsPromptDefaultsMigrationSlot] = '1';
      await writeDisk(disk);

      final coordinator = build(_FaultyFileOps(root));
      await coordinator.commitPatch(
        {1: 'da'},
        reason: 'harmlessNormalize',
        normalizeMerged: (merged) {
          // 与权威相同的重复赋值：允许，不应当失败。
          merged[settingsPromptTemplatesSlot] = '["existing"]';
          merged[settingsPromptTemplatesInitializedSlot] = '1';
          merged[settingsPromptDefaultsMigrationSlot] = '1';
        },
      );
      final after = await readDisk();
      expect(after[1], 'da');
      expect(after[settingsPromptTemplatesSlot], '["existing"]');
      expect(after[settingsPromptTemplatesInitializedSlot], '1');
      expect(after[settingsPromptDefaultsMigrationSlot], '1');
    });

    test('补丁无实际变化时不重写文件（避免无意义放大覆盖窗口）', () async {
      final ops = _FaultyFileOps(root);
      final coordinator = build(ops);
      await coordinator.commitPatch({1: defaults[1]}, reason: 'noop');
      expect(ops.replaceCalls, isEmpty);
      expect(ops.writeCalls, isEmpty);
    });

    test('负下标直接拒绝', () async {
      final coordinator = build(_FaultyFileOps(root));
      await expectLater(
        coordinator.commitPatch({-1: 'x'}),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('普通补丁失败：只撤本操作、不动别人', () {
    test('磁盘替换失败 → 本槽回滚，别人已成功字段保留，live 不发布', () async {
      final disk = List<String>.of(defaults);
      disk[170] = 'peer-kept';
      await writeDisk(disk);

      final ops = _FaultyFileOps(root)
        ..failStages.add(SettingsCommitStage.beforeDiskReplace);
      final coordinator = build(ops);
      final beforeLive = List<String>.of(live);

      await expectLater(
        coordinator.commitPatch({1: 'vd'}, reason: 'diskFail'),
        throwsA(isA<SettingsCommitException>()),
      );
      // 写盘前失败，disk 保持旧值，回滚只需补齐 prefs 镜像。
      expect(await readDisk(), disk, reason: '盘上回到提交前，且别人字段保留');
      expect(live, beforeLive, reason: '失败不发布 live');
      expect(await readPrefs(), disk, reason: '镜像与权威一致');
    });

    test('prefs 镜像失败 → 本槽回滚，抛 StateError 兼容语义', () async {
      final disk = List<String>.of(defaults);
      disk[170] = 'peer-kept';
      await writeDisk(disk);
      prefsStore.remainingFailures = 1;

      final coordinator = build(_FaultyFileOps(root));
      await expectLater(
        coordinator.commitPatch({1: 'vd'}, reason: 'prefsFail'),
        throwsA(isA<SettingsCommitException>()),
      );
      // SettingsCommitException 继承 StateError：既有捕获逻辑不用改。
      expect(
        () => throw SettingsCommitException('x'),
        throwsA(isA<StateError>()),
      );
      expect(await readDisk(), disk);
      expect(await readPrefs(), disk);
    });

    test('回滚本身也失败 → recoveryRequired 且阻断后续提交', () async {
      final ops = _FaultyFileOps(root);
      final coordinator = build(ops);
      // 第一次 prefs 失败触发回滚，第二次使回滚未完成；不是仅让首写失败。
      prefsStore.remainingFailures = 2;

      await expectLater(
        coordinator.commitPatch({1: 'vd'}, reason: 'rollbackFail'),
        throwsA(
          isA<SettingsCommitException>()
              .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue),
        ),
      );
      final writesAfterFailure = ops.writeCalls.length;
      final replacementsAfterFailure = ops.replaceCalls.length;
      expect(await readPendingRaw(), isNull, reason: '普通补丁不另造持久 journal');

      // 即使 IO 故障已消失，普通提交仍须阻断，不能靠无 pending 自动解除。
      await expectLater(
        coordinator.commitPatch({2: '0'}, reason: 'afterBlock'),
        throwsA(
          isA<SettingsCommitException>()
              .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue),
        ),
      );
      expect(ops.writeCalls.length, writesAfterFailure);
      expect(ops.replaceCalls.length, replacementsAfterFailure);

      // 最新权威里的无关字段必须保留，显式恢复只撤本次 changed mask。
      final latest = await readDisk();
      latest[170] = 'peer-after-failure';
      await writeDisk(latest);
      prefsStore.remainingFailures = 1;
      await expectLater(
        coordinator.recoverPending(),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)),
      );
      await expectLater(
        coordinator.commitPatch({2: '0'}),
        throwsA(isA<SettingsCommitException>()),
      );
      await coordinator.recoverPending();
      expect((await readDisk())[1], defaults[1]);
      expect((await readDisk())[170], 'peer-after-failure');
      expect(await readPrefs(), await readDisk());
      await coordinator.commitPatch({2: 'restored'}, reason: 'afterRecovery');
      expect((await readDisk())[2], 'restored');
    });
  });

  group('标签提交：prepare / commit 两阶段与崩溃窗口', () {
    Map<int, String> tagPatch() => <int, String>{
          settingsPromptTemplatesSlot: '[{"name":"解id","prompt":"x"}]',
          settingsPromptTemplatesInitializedSlot: '1',
          settingsPromptDefaultsMigrationSlot: '1',
        };

    test('成功提交：disk/prefs/live 三者一致，pending 记录被清理', () async {
      final coordinator = build(_FaultyFileOps(root));
      await coordinator.commitPromptTagPatch(tagPatch());
      final after = await readDisk();
      expect(after[settingsPromptTemplatesSlot],
          tagPatch()[settingsPromptTemplatesSlot]);
      expect(after[settingsPromptTemplatesInitializedSlot], '1');
      expect(after[settingsPromptDefaultsMigrationSlot], '1');
      expect(await readPrefs(), after);
      expect(live[settingsPromptTemplatesSlot],
          tagPatch()[settingsPromptTemplatesSlot]);
      expect(await readPendingRaw(), isNull, reason: '成功后必须清理本操作记录');
    });

    test('prepare 阶段写失败：零变更，无 pending 残留', () async {
      final ops = _FaultyFileOps(root)
        ..failStages.add(SettingsCommitStage.prepareWriting);
      final coordinator = build(ops);
      await expectLater(
        coordinator.commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitException>()),
      );
      expect(await readDisk(), defaults);
      expect(await readPrefs(), defaults);
      expect(await readPendingRaw(), isNull);
    });

    for (final afterReplace in [false, true]) {
      test('prepare rename ${afterReplace ? "完成后" : "完成前"}失败：按实际记录回收',
          () async {
        final ops = _FaultyFileOps(root);
        if (afterReplace) {
          ops.failAfterPendingReplaceIndex = 1;
        } else {
          ops.failBeforePendingReplaceIndex = 1;
        }
        final beforeLive = List<String>.of(live);
        await expectLater(
          build(ops).commitPromptTagPatch(tagPatch()),
          throwsA(isA<SettingsCommitException>()
              .having((e) => e.recoveryRequired, 'recoveryRequired', isFalse)
              .having((e) => e.cause, 'cause', isA<FileSystemException>())),
        );
        expect(await readDisk(), defaults);
        expect(await readPrefs(), defaults);
        expect(live, beforeLive);
        expect(await readPendingRaw(), isNull);
        expect(
          await File(
                  '${File(settingsPath).parent.path}/settings_commit/pending.json.tmp')
              .exists(),
          isFalse,
        );
      });
    }

    test('prepare 失败发现另一操作的真实记录：保留并阻断', () async {
      final otherPath = '${root.path}/other/settings';
      final otherLive = List<String>.of(defaults);
      final other = SettingsCommitCoordinator(
        settingsPath: () => otherPath,
        readLiveSettings: () => otherLive,
        defaultsProvider: () => defaults,
        onStage: (stage) {
          if (stage == SettingsCommitStage.prepared) {
            throw SettingsCommitSimulatedCrash(stage);
          }
        },
      );
      await expectLater(
        other.commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitSimulatedCrash>()),
      );
      await other.settle();
      final foreignRaw =
          await File('${root.path}/other/settings_commit/pending.json')
              .readAsString();
      final ops = _FaultyFileOps(root)
        ..afterPendingReplace = (path) async {
          await File(path).writeAsString(foreignRaw, flush: true);
          throw FileSystemException(
              'pending replaced by another operation', path);
        };
      await expectLater(
        build(ops).commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)),
      );
      expect(await readPendingRaw(), foreignRaw);
      expect(await readDisk(), defaults);
      expect(await readPrefs(), defaults);
      expect(live, defaults);
    });

    test('commit 决定之前崩溃：重启后按旧三槽恢复', () async {
      final ops = _FaultyFileOps(root)
        ..crashStages.add(SettingsCommitStage.afterDiskReplace);
      final coordinator = build(ops);
      await expectLater(
        coordinator.commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitSimulatedCrash>()),
      );

      // 崩溃现场：盘上已是新三槽，pending 记录阶段为 prepared。
      final crashed = await readDisk();
      expect(crashed[settingsPromptTemplatesSlot],
          tagPatch()[settingsPromptTemplatesSlot]);
      final pending = decodePending((await readPendingRaw())!);
      expect(pending['phase'], 'prepared');
      expect(pending['opId'], isNotEmpty);

      // 重启：内存状态清空，磁盘保留。
      SettingsCommitCoordinator.debugResetAllPathState();
      final restarted = build(_FaultyFileOps(root));
      await restarted.recoverPending();

      final recovered = await readDisk();
      expect(recovered[settingsPromptTemplatesSlot],
          defaults[settingsPromptTemplatesSlot],
          reason: '没有 commit 决定 → 按旧槽恢复');
      expect(recovered[settingsPromptTemplatesInitializedSlot],
          defaults[settingsPromptTemplatesInitializedSlot]);
      expect(recovered[settingsPromptDefaultsMigrationSlot],
          defaults[settingsPromptDefaultsMigrationSlot]);
      expect(await readPendingRaw(), isNull);
      expect(await readPrefs(), recovered);
    });

    test('commit 决定之后崩溃：重启后按新三槽恢复（不能当失败重补标签）', () async {
      // 第二次替换 pending.json 才是"决定已确立"；此时崩溃，记录阶段为 committed。
      final ops = _FaultyFileOps(root)..crashAtPendingReplaceIndex = 2;
      final coordinator = build(ops);
      await expectLater(
        coordinator.commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitSimulatedCrash>()),
      );
      final pending = decodePending((await readPendingRaw())!);
      expect(pending['phase'], 'committed');

      SettingsCommitCoordinator.debugResetAllPathState();
      final restarted = build(_FaultyFileOps(root));
      await restarted.recoverPending();

      final recovered = await readDisk();
      expect(recovered[settingsPromptTemplatesSlot],
          tagPatch()[settingsPromptTemplatesSlot],
          reason: '已有 commit 决定 → 按新槽恢复');
      expect(recovered[settingsPromptDefaultsMigrationSlot], '1');
      expect(await readPendingRaw(), isNull);
    });

    test('第二次 pending rename 已完成后普通 IO 抛错：只前滚并保留 committed 记录', () async {
      final ops = _FaultyFileOps(root)..failAfterPendingReplaceIndex = 2;
      final coordinator = build(ops);

      await coordinator.commitPromptTagPatch(tagPatch());

      final pendingRaw = await readPendingRaw();
      expect(pendingRaw, isNotNull);
      expect(decodePending(pendingRaw!)['phase'], 'committed');
      expect((await readDisk())[settingsPromptTemplatesSlot],
          tagPatch()[settingsPromptTemplatesSlot]);
      expect((await readDisk())[settingsPromptDefaultsMigrationSlot], '1');
      expect(await readPrefs(), await readDisk());
      expect(live[settingsPromptTemplatesSlot],
          tagPatch()[settingsPromptTemplatesSlot]);

      SettingsCommitCoordinator.debugResetAllPathState();
      await build(_FaultyFileOps(root)).recoverPending();
      expect(await readPendingRaw(), isNull);
      expect((await readDisk())[settingsPromptTemplatesSlot],
          tagPatch()[settingsPromptTemplatesSlot]);
    });

    test('未知 pending phase：保持未知阻断，不猜槽且不写盘', () async {
      final crashOps = _FaultyFileOps(root)
        ..crashStages.add(SettingsCommitStage.afterDiskReplace);
      await expectLater(
        build(crashOps).commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitSimulatedCrash>()),
      );
      final pendingFile = File(
          '${File(settingsPath).parent.path}/settings_commit/pending.json');
      final pending = decodePending(await pendingFile.readAsString());
      pending['phase'] = 'future-phase';
      await pendingFile.writeAsString(jsonEncode(pending), flush: true);
      final diskBefore = await readDisk();

      SettingsCommitCoordinator.debugResetAllPathState();
      final ops = _FaultyFileOps(root);
      final restarted = build(ops);
      await expectLater(
        restarted.recoverPending(),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)
            .having((e) => e.retryable, 'retryable', isFalse)),
      );

      expect(restarted.protectedSlotsUnknown, isTrue);
      expect(restarted.applyProvisionalProtectedSlots(diskBefore), diskBefore);
      expect(await readDisk(), diskBefore);
      expect(await pendingFile.readAsString(), jsonEncode(pending));
      expect(ops.writeCalls, isEmpty);
      expect(ops.replaceCalls, isEmpty);
    });

    test('有效 JSON journal 含普通槽键：冷恢复零写并保留原文', () async {
      final crashOps = _FaultyFileOps(root)
        ..crashStages.add(SettingsCommitStage.afterDiskReplace);
      await expectLater(
        build(crashOps).commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitSimulatedCrash>()),
      );
      final pendingFile = File(
          '${File(settingsPath).parent.path}/settings_commit/pending.json');
      final pending = decodePending(await pendingFile.readAsString());
      final oldSlots = Map<String, String>.from(pending['oldSlots'] as Map)
        ..['1'] = 'old-ordinary';
      final newSlots = Map<String, String>.from(pending['newSlots'] as Map)
        ..['1'] = 'new-ordinary';
      pending['oldSlots'] = oldSlots;
      pending['newSlots'] = newSlots;
      final invalidRaw = jsonEncode(pending);
      await pendingFile.writeAsString(invalidRaw, flush: true);
      final diskBefore = await readDisk();
      final prefsBefore = await readPrefs();

      SettingsCommitCoordinator.debugResetAllPathState();
      final ops = _FaultyFileOps(root);
      final restarted = build(ops);
      await expectLater(
        restarted.recoverPending(),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)
            .having((e) => e.retryable, 'retryable', isFalse)),
      );
      expect(restarted.protectedSlotsUnknown, isTrue);
      expect(await readDisk(), diskBefore);
      expect(await readPrefs(), prefsBefore);
      expect(await pendingFile.readAsString(), invalidRaw);
      expect(ops.writeCalls, isEmpty);
      expect(ops.replaceCalls, isEmpty);
    });

    test('有效 JSON journal old/new 键集不匹配：冷恢复零写并阻断', () async {
      final crashOps = _FaultyFileOps(root)
        ..crashStages.add(SettingsCommitStage.afterDiskReplace);
      await expectLater(
        build(crashOps).commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitSimulatedCrash>()),
      );
      final pendingFile = File(
          '${File(settingsPath).parent.path}/settings_commit/pending.json');
      final pending = decodePending(await pendingFile.readAsString());
      final newSlots = Map<String, String>.from(pending['newSlots'] as Map)
        ..remove('$settingsPromptDefaultsMigrationSlot');
      pending['newSlots'] = newSlots;
      final invalidRaw = jsonEncode(pending);
      await pendingFile.writeAsString(invalidRaw, flush: true);
      final diskBefore = await readDisk();
      final prefsBefore = await readPrefs();

      SettingsCommitCoordinator.debugResetAllPathState();
      final ops = _FaultyFileOps(root);
      final restarted = build(ops);
      await expectLater(
        restarted.recoverPending(),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)
            .having((e) => e.retryable, 'retryable', isFalse)),
      );
      expect(restarted.protectedSlotsUnknown, isTrue);
      var callbackEntered = false;
      await expectLater(
        restarted.resetForAppDataClear(duringReset: (_) async {
          callbackEntered = true;
        }),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)),
      );
      expect(callbackEntered, isFalse);
      expect(await readDisk(), diskBefore);
      expect(await readPrefs(), prefsBefore);
      expect(await pendingFile.readAsString(), invalidRaw);
      expect(ops.writeCalls, isEmpty);
      expect(ops.replaceCalls, isEmpty);
    });

    test('恢复期间再失败：保留 pending、阻断提交、不伪称回滚成功', () async {
      final ops = _FaultyFileOps(root)
        ..crashStages.add(SettingsCommitStage.afterDiskReplace);
      final coordinator = build(ops);
      await expectLater(
        coordinator.commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitSimulatedCrash>()),
      );

      SettingsCommitCoordinator.debugResetAllPathState();
      // 重启后恢复时磁盘又坏了：恢复必须失败并保留记录。
      final brokenOps = _FaultyFileOps(root)..breakReplaceTarget = true;
      final restarted = build(brokenOps);
      await expectLater(
        restarted.recoverPending(),
        throwsA(
          isA<SettingsCommitException>()
              .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue),
        ),
      );
      expect(await readPendingRaw(), isNotNull, reason: 'pending 必须保留');

      // 阻断：此时任何标签提交都不许继续写。
      await expectLater(
        restarted
            .commitPromptTagPatch({settingsPromptDefaultsMigrationSlot: '0'}),
        throwsA(
          isA<SettingsCommitException>()
              .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue),
        ),
      );

      // 冷读用"协议上有依据"的取值覆盖半提交三槽：prepared → 旧槽。
      final provisional =
          restarted.applyProvisionalProtectedSlots(await readDisk());
      expect(provisional[settingsPromptTemplatesSlot],
          defaults[settingsPromptTemplatesSlot],
          reason: '不得把半提交的新标签当成功状态交给控制器');

      // 关闭真实 IO 故障，保留半提交盘面，由协调器自己完成旧槽恢复。
      brokenOps.breakReplaceTarget = false;
      await restarted.recoverPending();
      expect(await readPendingRaw(), isNull);
      final recovered = await readDisk();
      expect(recovered[settingsPromptTemplatesSlot],
          defaults[settingsPromptTemplatesSlot]);
    });

    test('只接受 180/181/182/183；其它槽 ArgumentError', () async {
      final coordinator = build(_FaultyFileOps(root));
      await expectLater(
        () => coordinator.commitPromptTagPatch({1: 'dd'}),
        throwsA(isA<ArgumentError>()),
      );
      // 136 允许与标签一起提交（长期开关）。
      await coordinator
          .commitPromptTagPatch({settingsPromptTagsLongTermSlot: '1'});
      expect((await readDisk())[settingsPromptTagsLongTermSlot], '1');
    });

    test('标签提交失败只撤本操作三槽，不动别人成功的普通字段', () async {
      final disk = List<String>.of(defaults);
      disk[170] = 'peer-kept';
      await writeDisk(disk);
      prefsStore.remainingFailures = 1;

      final coordinator = build(_FaultyFileOps(root));
      await expectLater(
        coordinator.commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitException>()),
      );
      final after = await readDisk();
      expect(after[settingsPromptTemplatesSlot],
          defaults[settingsPromptTemplatesSlot]);
      expect(after[settingsPromptDefaultsMigrationSlot],
          defaults[settingsPromptDefaultsMigrationSlot]);
      expect(after[170], 'peer-kept', reason: '别人的字段不能跟着回滚');
      expect(await readPendingRaw(), isNull, reason: '回滚成功要清记录');
    });

    test('reset preflight 删除 pending 失败不进入 callback，修复后 retry 才放开', () async {
      final ops = _FaultyFileOps(root)
        ..crashStages.add(SettingsCommitStage.afterDiskReplace);
      final coordinator = build(ops);
      await expectLater(
        coordinator.commitPromptTagPatch(tagPatch()),
        throwsA(isA<SettingsCommitSimulatedCrash>()),
      );
      final pendingBefore = await readPendingRaw();
      expect(decodePending(pendingBefore!)['phase'], 'prepared');
      ops.crashStages.clear();
      ops.failDeleteSuffixes.add('pending.json');
      var callbackEntered = false;

      await expectLater(
        coordinator.resetForAppDataClear(duringReset: (_) async {
          callbackEntered = true;
        }),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.recoveryRequired, 'recoveryRequired', isTrue)),
      );

      expect(callbackEntered, isFalse,
          reason: 'journal 清理未确认前不能触碰 reset callback 数据');
      expect((await readDisk())[settingsPromptTemplatesSlot],
          defaults[settingsPromptTemplatesSlot],
          reason: 'prepared 的 phase 有据恢复旧槽，不算 reset 破坏');
      expect((await readDisk())[settingsPromptDefaultsMigrationSlot],
          defaults[settingsPromptDefaultsMigrationSlot]);
      expect(await readPrefs(), await readDisk(),
          reason: 'pre-recovery 后 prefs 与旧权威一致');
      expect(await readPendingRaw(), pendingBefore,
          reason: '删除失败必须留下 durable journal');
      await expectLater(
        coordinator.commitPatch({2: 'blocked-during-reset'}),
        throwsA(isA<SettingsCommitException>()),
      );

      ops.failDeleteSuffixes.clear();
      await coordinator.resetForAppDataClear(duringReset: (_) async {
        callbackEntered = true;
      });
      expect(callbackEntered, isTrue);
      expect(await readPendingRaw(), isNull);
      await coordinator.commitPatch({2: 'after-reset-retry'});
      expect((await readDisk())[2], 'after-reset-retry');
    });

    test('清理记录失败但已提交：按已提交处理，不重补标签', () async {
      final ops = _FaultyFileOps(root)..failDeleteSuffixes.add('pending.json');
      final coordinator = build(ops);
      await coordinator.commitPromptTagPatch(tagPatch());

      final after = await readDisk();
      expect(after[settingsPromptTemplatesSlot],
          tagPatch()[settingsPromptTemplatesSlot]);
      // 记录删不掉：内容仍是 committed，重启按新槽恢复（幂等，不会重补标签）。
      final pendingRaw = await readPendingRaw();
      expect(pendingRaw, isNotNull);
      expect(decodePending(pendingRaw!)['phase'], 'committed');

      SettingsCommitCoordinator.debugResetAllPathState();
      final restarted = build(_FaultyFileOps(root));
      await restarted.recoverPending();
      expect((await readDisk())[settingsPromptTemplatesSlot],
          tagPatch()[settingsPromptTemplatesSlot]);
      expect(await readPendingRaw(), isNull);
    });
  });

  group('队列与权威读取', () {
    test('并发补丁串行合并：两个不同槽都保留', () async {
      final coordinator = build(_FaultyFileOps(root));
      await Future.wait(<Future<void>>[
        coordinator.commitPatch({1: 'ld'}, reason: 'a'),
        coordinator.commitPatch({2: '0'}, reason: 'b'),
        coordinator.commitPatch({3: '1'}, reason: 'c'),
      ]);
      final after = await readDisk();
      expect(after[1], 'ld');
      expect(after[2], '0');
      expect(after[3], '1');
    });

    test('readAuthoritativeSettings 先恢复 pending 再读，返回非半提交值', () async {
      final ops = _FaultyFileOps(root)
        ..crashStages.add(SettingsCommitStage.afterDiskReplace);
      final coordinator = build(ops);
      await expectLater(
        coordinator.commitPromptTagPatch(<int, String>{
          settingsPromptDefaultsMigrationSlot: '1',
        }),
        throwsA(isA<SettingsCommitSimulatedCrash>()),
      );

      SettingsCommitCoordinator.debugResetAllPathState();
      final restarted = build(_FaultyFileOps(root));
      final authoritative = await restarted.readAuthoritativeSettings();
      expect(authoritative[settingsPromptDefaultsMigrationSlot],
          defaults[settingsPromptDefaultsMigrationSlot],
          reason: '读取前必须先恢复 prepared 记录');
      expect(await readPendingRaw(), isNull);
    });

    test('peer authority is not recaptured as a stale local delta', () async {
      final peer = List<String>.of(defaults)..[170] = 'peer-value';
      await writeDisk(peer);
      final coordinator = build(_FaultyFileOps(root));
      coordinator.registerColdReadBaseline(live);

      await coordinator.commitPatch({1: 'first-local'}, reason: 'peerRebase');
      expect(coordinator.captureSnapshotDelta(), isEmpty,
          reason: '未改变的陈旧 live 不应被误认作本地编辑');

      live[2] = 'later-local';
      final delta = coordinator.captureSnapshotDelta();
      expect(delta, {2: 'later-local'});
      await coordinator.commitCapturedSnapshot(delta);
      final after = await readDisk();
      expect(after[170], 'peer-value');
      expect(after[2], 'later-local');
    });

    test('同槽晚列表替换保留为下一次差量', () async {
      final coordinator = build(
        _FaultyFileOps(root),
        onStage: (stage) {
          if (stage == SettingsCommitStage.beforePublishLive) {
            live = List<String>.of(live)..[1] = 'late-local';
          }
        },
      );
      coordinator.registerColdReadBaseline(live);
      live[1] = 'captured-local';
      final firstDelta = coordinator.captureSnapshotDelta();
      await coordinator.commitCapturedSnapshot(firstDelta);

      expect((await readDisk())[1], 'captured-local');
      expect(live[1], 'late-local');
      final nextDelta = coordinator.captureSnapshotDelta();
      expect(nextDelta, {1: 'late-local'});
      await coordinator.commitCapturedSnapshot(nextDelta);
      expect((await readDisk())[1], 'late-local');
    });

    test('冷读基线：登记后 delta 只含真正改过的槽', () async {
      final coordinator = build(_FaultyFileOps(root));
      coordinator.registerColdReadBaseline(live);
      live[1] = 'vd';
      live[170] = 'new';
      final delta = coordinator.captureSnapshotDelta();
      expect(delta.keys.toSet(), {1, 170});
      expect(delta[settingsPromptTemplatesSlot], isNull,
          reason: '受保护三槽永远不进普通快照 delta');
    });

    test('没有基线时 delta 覆盖全部非保护槽（等价改动前的全量快照语义）', () async {
      final coordinator = build(_FaultyFileOps(root));
      final delta = coordinator.captureSnapshotDelta();
      expect(delta.length, defaults.length - settingsProtectedTagSlots.length);
      expect(delta.containsKey(settingsPromptTemplatesSlot), isFalse);
    });

    test('reset callback 持有设置门禁，token 内读写不自锁', () async {
      final coordinator = build(_FaultyFileOps(root));
      final entered = Completer<void>();
      final release = Completer<void>();
      final reset = coordinator.resetForAppDataClear(
        duringReset: (token) async {
          expect(await coordinator.readAuthoritativeSettings(resetToken: token),
              defaults);
          await coordinator.commitPatch({1: 'reset-value'}, resetToken: token);
          entered.complete();
          await release.future;
        },
      );

      await entered.future;
      await expectLater(
        coordinator.commitPatch({2: 'stale-value'}),
        throwsA(isA<SettingsCommitException>()),
      );
      release.complete();
      await reset;
      final after = await readDisk();
      expect(after[1], 'reset-value');
      expect(after[2], defaults[2]);

      await coordinator.commitPatch({2: 'after-reset'});
      expect((await readDisk())[2], 'after-reset');
    });

    test('损坏的 settings 文件：普通补丁改名留证后继续，标签提交拒绝覆盖原文', () async {
      await File(settingsPath).writeAsString('{not json', flush: true);

      // 标签提交（strict）必须拒绝并保留原文。
      final coordinator = build(_FaultyFileOps(root));
      await expectLater(
        coordinator
            .commitPromptTagPatch({settingsPromptDefaultsMigrationSlot: '1'}),
        throwsA(isA<SettingsCommitException>()
            .having((e) => e.retryable, 'retryable', isFalse)),
      );
      expect(await File(settingsPath).readAsString(), '{not json');

      // 普通补丁：把坏文件改名留证，再按 prefs 继续（否则一个坏文件会让
      // "改一个开关"永久失败）。
      await coordinator.commitPatch({1: 'vd'}, reason: 'repair');
      final dir = File(settingsPath).parent;
      final quarantined = await dir
          .list()
          .where((e) => e.path.contains('settings.corrupt-'))
          .toList();
      expect(quarantined, isNotEmpty, reason: '坏文件必须留证而不是被直接覆盖');
      expect((await readDisk())[1], 'vd');
    });
  });
}
