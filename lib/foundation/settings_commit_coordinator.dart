import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'log.dart';
import 'settings_layout_map.dart';

/// 设置数组里与 AI 提示词标签相关的固定下标（注释里的「新=…」指 18 计划新布局，
/// 「旧=…」指重排前的旧布局）。
///
/// 这里集中定义，是因为磁盘上的设置数组是**按下标**存值的裸列表：任何一处
/// 手写 `180`/`182`/`183` 都会在下一次调整槽位时静默错位。其它模块（AI 设置页、
/// 导入导出、测试）必须从这里 import，而不是各自写字面量。
///
/// ⚠️ 标签族四个槽的旧→新编号**不一一对应**（18 计划 §6.6 第 5 条）：旧 132→
/// 新 180（模板）、旧 136→新 181（长期开关）、旧 137→新 182（一次性初始化标记）、
/// 旧 180→新 183（默认标签迁移版本）。**以常量名为唯一权威**，review 时禁止按
/// 数字直觉比对。
const int settingsPromptTemplatesSlot = 180;
const int settingsPromptTagsLongTermSlot = 181;
const int settingsPromptTemplatesInitializedSlot = 182;
const int settingsPromptDefaultsMigrationSlot = 183;

/// **受保护**的标签槽：只有 [SettingsCommitCoordinator.commitPromptTagPatch]
/// 能写。普通 `updateSettings` 的全量快照、以及任何显式补丁都不许碰这三槽——
/// 旧快照把 180/182/183（旧 132/137/180）覆盖回旧值，就会出现"用户删掉的标签
/// 自己长回来"、"迁移重复执行"之类的静默错误。
const Set<int> settingsProtectedTagSlots = <int>{
  settingsPromptTemplatesSlot,
  settingsPromptTemplatesInitializedSlot,
  settingsPromptDefaultsMigrationSlot,
};

/// 标签"同族"槽：180/181/182/183（旧 132/136/137/180）。只有这四槽允许走
/// [SettingsCommitCoordinator.commitPromptTagPatch]；181（旧 136）是长期开关，
/// 它不是受保护槽（可被普通补丁写），但允许与标签列表同一次提交。
const Set<int> settingsPromptTagFamilySlots = <int>{
  settingsPromptTemplatesSlot,
  settingsPromptTagsLongTermSlot,
  settingsPromptTemplatesInitializedSlot,
  settingsPromptDefaultsMigrationSlot,
};

/// **旧布局**（18 计划重排前 185 槽布局）标签族四槽：132/136/137/180。
///
/// 只用于解码旧格式 pending journal（`format == 1`）——见
/// [SettingsCommitCoordinator.upgradeJournalToNewLayout]。**新代码不得再按这些
/// 索引读写设置**：它们在旧布局里是标签族，在新布局里已经被别的模块占用（例如
/// 旧 132 → 新 132 是阅读器预留、旧 137 → 新 137 是收藏查询槽），按旧索引写盘
/// 是不可逆的数据损坏。
///
/// 旧→新的落点唯一来源是 [kOldToNewSettingsSlot]（转换步骤逐键查表），本集合
/// 只负责「旧记录键是否合法」的校验，不得扩建为第二份映射真相，且**不得**用于
/// 新格式（`format == 2`）journal 的解码。
const Set<int> _legacyPromptTagFamilySlots = <int>{132, 136, 137, 180};

/// 一次设置提交在物理层会经过的阶段。
///
/// 只用于故障注入：测试在某个阶段抛出 [SettingsCommitSimulatedCrash]，等价于
/// "进程在该窗口被杀死"，协议不会执行任何回滚（真实进程死亡也不会）。
enum SettingsCommitStage {
  /// 写 prepare 记录之前。
  prepareWriting,

  /// prepare 记录已持久化。
  prepared,

  /// 同目录替换权威文件之前。
  beforeDiskReplace,

  /// 权威文件已被替换（新内容已在盘上）。
  afterDiskReplace,

  /// 写 prefs 镜像之前。
  beforePrefsMirror,

  /// prefs 镜像已写入。
  afterPrefsMirror,

  /// 写 commit 决定之前。
  beforeCommitDecision,

  /// commit 决定已持久化（此点之后重启必须按新槽恢复）。
  afterCommitDecision,

  /// 发布 live 快照之前。
  beforePublishLive,

  /// 清理本操作记录之前。
  beforeRecordCleanup,

  /// 本操作记录已清理。
  afterRecordCleanup,

  /// 冷读/提交前的 pending 恢复完成。
  afterRecovery,
}

/// 模拟"进程在某个提交窗口被杀死"。
///
/// 与普通异常的区别是：协议**不会**执行回滚，pending 记录会原样留在盘上，
/// 由下一次 [SettingsCommitCoordinator.recoverPending]（或重启后的冷读）处理。
/// 只应由测试通过构造参数 `onStage` 注入。
class SettingsCommitSimulatedCrash implements Exception {
  const SettingsCommitSimulatedCrash(this.stage);

  final SettingsCommitStage stage;

  @override
  String toString() => 'SettingsCommitSimulatedCrash(${stage.name})';
}

/// 设置提交失败。
///
/// 继承 [StateError] 是刻意的：设置写入失败在既有代码/测试里的语义就是
/// `StateError('设置保存失败')`，保持兼容，避免调用方把所有 `StateError`
/// 捕获逻辑改成新类型。
class SettingsCommitException extends StateError {
  SettingsCommitException(
    String message, {
    this.opId,
    this.recoveryRequired = false,
    this.retryable = true,
    this.cause,
  }) : super(message);

  /// 失败的那次操作 id；不是由具体操作引起的失败为 null。
  final String? opId;

  /// true 表示回滚/恢复**没有**完成：pending 记录仍在盘上，必须先
  /// `await recoverPending()` 成功，之后其它设置提交才会重新放行。
  final bool recoveryRequired;

  /// false 表示重试同一操作也不会成功（例如设置文件结构损坏）。
  final bool retryable;

  /// 底层原始异常，便于日志定位；不要直接展示给用户。
  final Object? cause;

  @override
  String toString() => 'SettingsCommitException($message'
      '${opId == null ? '' : ', opId: $opId'}'
      '${recoveryRequired ? ', recoveryRequired' : ''}'
      '${retryable ? '' : ', notRetryable'}'
      '${cause == null ? '' : ', cause: $cause'})';
}

/// 仅供同一设置路径的 app-data reset callback 使用；不能跨路径或跨 reset 复用。
class SettingsCommitResetToken {
  const SettingsCommitResetToken._(this._owner);

  final Object _owner;
}

/// 一次补丁提交的前后权威快照。
class SettingsCommitReport {
  const SettingsCommitReport({
    required this.base,
    required this.merged,
    required this.changedSlots,
  });

  /// 提交前从 disk（缺失时回退 prefs/live）读到的权威数组，已补齐到默认长度。
  final List<String> base;

  /// 实际落盘并发布的数组。
  final List<String> merged;

  /// 相对 [base] 真正变化的槽位。
  final Set<int> changedSlots;
}

/// 物理文件操作的最小接口。
///
/// 默认实现直接落 `dart:io`（[IoSettingsCommitFileOps]）。测试可以包一层真实
/// 实现：既能观察真实文件行为，又能在指定阶段制造真实 IO 异常（例如把目标路径
/// 变成目录、模拟磁盘写失败）。**不要**用它伪造"写成功但没写"，那会让崩溃窗口
/// 的测试失去意义。
abstract class SettingsCommitFileOps {
  Future<bool> exists(String path);

  /// 返回文件内容；文件不存在返回 null。真实 IO 错误按异常抛出。
  Future<String?> readString(String path);

  /// 创建（或截断）文件并 flush 到操作系统。
  Future<void> writeString(String path, String content);

  /// 同目录原子替换：先写临时文件，再 rename 到 [to]。
  Future<void> replaceFile({required String from, required String to});

  Future<void> delete(String path);

  Future<void> ensureDirectory(String path);
}

class IoSettingsCommitFileOps implements SettingsCommitFileOps {
  const IoSettingsCommitFileOps();

  @override
  Future<bool> exists(String path) => File(path).exists();

  @override
  Future<String?> readString(String path) async {
    final file = File(path);
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  @override
  Future<void> writeString(String path, String content) =>
      File(path).writeAsString(content, flush: true);

  @override
  Future<void> replaceFile({required String from, required String to}) async {
    await File(from).rename(to);
  }

  @override
  Future<void> delete(String path) async {
    final file = File(path);
    if (await file.exists()) await file.delete();
  }

  @override
  Future<void> ensureDirectory(String path) =>
      Directory(path).create(recursive: true);
}

/// 按**规范化 settings 文件路径**串行的设置提交协调器。
///
/// ## 为什么需要它
///
/// 改动前，设置至少有四条互不知情的物理写入口：`Appdata.updateSettings`
/// 全量快照、`Appdata.setSearchMode`、`ComicSourcePreferences.save` 全量
/// 快照 + 尽力回滚、`UserDataTransfer` 直接 `writeAsString`。它们都基于**调用
/// 方手里的旧快照**写整份文件，于是并发时后完成的一方会把先完成者的成功字段
/// 覆盖回去；`180/182/183`（旧 132/137/180）这类"迁移版本 / 一次性标记"槽一旦
/// 被旧快照回滚，就是数据损坏而不是显示问题。
///
/// 本类只做一件事：把这几条入口收敛成**同一条队列 + 同一套合并规则**，
/// 不动任何业务 setter、不改任何设置项的语义。
///
/// ## 不变量
///
/// 1. **disk 权威、prefs 镜像**：权威数组永远以 settings 文件为准；文件缺失
///    才回退 prefs，再回退 live。镜像落后不影响正确性（冷读先看 disk）。
/// 2. **同路径单队列**：队列与 pending 状态挂在"规范化绝对路径"上，而不是挂在
///    某个 `Appdata` 实例上。因此 `clearAppdata` 重建 `Appdata`、测试换实例，
///    都不会产生两个写者。
/// 3. **普通补丁只写自己的槽**：补丁在队列内与**最新权威**合并，绝不整份覆盖。
///    这正是"别人的成功写不会被我回滚"的实现方式。
/// 4. **受保护三槽 180/182/183（旧 132/137/180）只有标签协议能写**：普通补丁带
///    这三槽直接 [ArgumentError]，不静默忽略；全量快照也拿不到写权限。
/// 5. **标签提交是 prepare/commit 两阶段**：commit 决定落盘之前崩溃/失败一律
///    按**旧三槽**恢复；落盘之后按**新三槽**恢复。恢复总是与"最新其它字段"
///    合并，所以不会顺手回滚别人。
///
/// ## 明确不做
///
/// 普通补丁（槽 1、221、191、导入前缀等）**不写 journal**：它们的原子性由
/// "同目录替换 + flush" 提供，prefs 镜像失败时只需回滚本补丁的槽。真正的
/// 两阶段只给标签用，因为只有那三槽存在"旧快照回滚 = 数据损坏"的问题。
class SettingsCommitCoordinator {
  SettingsCommitCoordinator({
    required String Function() settingsPath,
    required List<String> Function() readLiveSettings,
    List<String> Function()? defaultsProvider,
    SettingsCommitFileOps fileOps = const IoSettingsCommitFileOps(),
    void Function(SettingsCommitStage stage)? onStage,
  })  : _settingsPath = settingsPath,
        _readLive = readLiveSettings,
        _defaultsProvider = defaultsProvider,
        _fileOps = fileOps,
        _onStage = onStage;

  final String Function() _settingsPath;

  /// 返回**当前 live 设置数组本身**（可变引用）。协调器在提交成功后只就地改
  /// “本次变化的槽 + 受保护三槽”，其余 live 值原样保留——整份替换会把调用方
  /// 在提交期间刚改的下一个字段抹回旧值。
  final List<String> Function() _readLive;

  final List<String> Function()? _defaultsProvider;
  final SettingsCommitFileOps _fileOps;

  /// 仅供测试注入故障；生产为 null。
  final void Function(SettingsCommitStage stage)? _onStage;

  /// 当前 Dart isolate 内的路径状态；不构成跨 isolate/engine 的文件锁。
  static final Map<String, _PathState> _pathStates = <String, _PathState>{};

  /// 仅供测试模拟"进程重启"：丢掉全部队列/pending/基线记忆，磁盘内容保持。
  @visibleForTesting
  static void debugResetAllPathState() => _pathStates.clear();

  /// 当前路径的恢复错误；journal 错误由显式恢复清除，reset 错误只由重试重置清除。
  SettingsCommitException? get recoveryError =>
      _state().blocked ?? _state().resetFailure;

  /// 因设置布局无法判读而**永久**阻断全部设置提交（18 计划步骤 1.4 / M5）。
  ///
  /// 为什么永久：布局阻断表示磁盘上的设置数组无法证明处于哪套槽位语义（损坏 /
  /// 未知长度 / 版本章不匹配 / 备份失败等），按任何一套解释继续写盘都可能把值
  /// 写进错误的槽且不可逆；重试同一操作不会改变判读结果。因此这里落地的异常
  /// 固定为 `retryable: false`，不提供普通提交路径的「恢复 pending 后重试」，
  /// 只能人工修复磁盘布局后重启。
  ///
  /// 阻断后受影响的入口：`commitPatch` / `commitCapturedSnapshot` /
  /// `commitPromptTagPatch` / `readAuthoritativeSettings` / `upgradeJournalToNewLayout`
  /// 由既有 [_throwIfBlocked] 前置检查拦截；`recoverPending` 由永久阻断守卫拦截；
  /// `Appdata._updateSettings` 在首行用 [recoveryError] 拦截并显式置
  /// `settingsReadinessError`。`readDataFromJson` 由布局入口守卫拦在写盘前。
  ///
  /// 除布局判读失败外，**旧 journal 升级失败**（未知 format / 记录损坏 / 转换
  /// 写盘失败）也走本 API：那同样表示盘面槽位语义无法证明，按任何一套布局继续
  /// 恢复都会写错槽（见 [upgradeJournalToNewLayout]）。
  ///
  /// 不能当普通失败处理：普通 IO 失败可以重试，且不会改变槽位语义；布局阻断
  /// 是**语义层**阻断，继续提交只会扩大损坏面。调用方只应记录日志并保持
  /// `settingsReady == false`，不得清空、覆盖或「重置」磁盘。
  void blockForLayoutMigration(SettingsCommitException reason) {
    final state = _state();
    // 不另造标志：复用既有 `_PathState.blocked`。传进来的异常若被误构造为
    // 可重试，仍在这里强制为永久，保证「布局阻断不可重试」不依赖调用方。
    state.blocked = reason.retryable
        ? SettingsCommitException(
            reason.message,
            opId: reason.opId,
            recoveryRequired: true,
            retryable: false,
            cause: reason.cause,
          )
        : reason;
  }

  /// true 表示 pending 无法解码或读取，标签槽没有可证明的旧/新值。
  bool get protectedSlotsUnknown => _state().protectedSlotsUnknown;

  /// 仅供测试观察当前登记了几条路径。
  @visibleForTesting
  static int get debugPathStateCount => _pathStates.length;

  // ── 对调用方暴露的能力 ───────────────────────────────────────────────────

  /// 冷读完成时登记"已发布基线"。
  ///
  /// `updateSettings` 用它来区分"本次改动的槽"和"盘上已有的槽"：没有基线时
  /// （例如启动前的代码直接写设置）只能把 live 当作全量快照处理，这与改动前
  /// 的行为一致。
  void registerColdReadBaseline(
    List<String> values, {
    SettingsCommitResetToken? resetToken,
  }) {
    final state = _state();
    _assertResetAccess(state, resetToken);
    state.published = List<String>.of(values);
    state.snapshotBaseline = List<String>.of(values);
    state.pendingSnapshotDelta.clear();
  }

  /// 用新读到的权威重基线，但保留仍未落盘的本地差量。
  void rebaseAuthoritativeSnapshot(
    List<String> values, {
    required Map<int, String> preserveLocalDelta,
    SettingsCommitResetToken? resetToken,
  }) {
    final state = _state();
    _assertResetAccess(state, resetToken);
    state.published = List<String>.of(values);
    state.snapshotBaseline = List<String>.of(values);
    state.pendingSnapshotDelta
      ..clear()
      ..addEntries(preserveLocalDelta.entries.where(
        (entry) => _slotAt(values, entry.key) != entry.value,
      ));
  }

  /// 同步捕获相对上次观察到的 live 列表的真实本地变化。
  ///
  /// 权威快照单独维护：peer 已写入但 live 尚未更新的槽不会被误当成本地编辑；
  /// 已捕获但尚未成功落盘的差量会一直保留，直到某次提交确实包含该值。
  Map<int, String> captureSnapshotDelta({
    SettingsCommitResetToken? resetToken,
  }) {
    final state = _state();
    _assertResetAccess(state, resetToken);
    final live = _readLive();
    final baseline = state.snapshotBaseline;
    for (var i = 0; i < live.length; i++) {
      if (settingsProtectedTagSlots.contains(i)) continue;
      if (baseline == null || i >= baseline.length || baseline[i] != live[i]) {
        final authority = state.published;
        if (authority != null && _slotAt(authority, i) == live[i]) {
          state.pendingSnapshotDelta.remove(i);
        } else {
          state.pendingSnapshotDelta[i] = live[i];
        }
      }
    }
    state.snapshotBaseline = List<String>.of(live);
    return Map<int, String>.of(state.pendingSnapshotDelta);
  }

  /// 提交一个**显式补丁**：只改 [changes] 里的槽，其余字段一律取最新权威。
  ///
  /// 带受保护三槽（180/182/183）会 [ArgumentError]（不静默忽略）——它们属于
  /// [commitPromptTagPatch]。补丁在队列内与最新 disk 权威合并，所以并发时
  /// 不会抹掉别人已成功的字段。
  ///
  /// [normalizeMerged] 在合并之后、落盘之前调用，允许调用方按合并结果重算
  /// 派生槽（例如 171 的来源设置 JSON 必须基于合并后的数组重新编码）。
  Future<void> commitPatch(
    Map<int, String> changes, {
    String reason = 'patch',
    void Function(List<String> merged)? normalizeMerged,
    SettingsCommitResetToken? resetToken,
    Set<int> forcePublishSlots = const <int>{},
  }) async {
    await commitPatchWithReport(
      changes,
      reason: reason,
      normalizeMerged: normalizeMerged,
      resetToken: resetToken,
      forcePublishSlots: forcePublishSlots,
    );
  }

  /// 同 [commitPatch]，额外返回合并前后的权威快照。
  ///
  /// `ComicSourcePreferences` 需要它来比较"启用状态是否变化"，从而只在真正
  /// 变化时触发来源通知。
  Future<SettingsCommitReport> commitPatchWithReport(
    Map<int, String> changes, {
    String reason = 'patch',
    void Function(List<String> merged)? normalizeMerged,
    SettingsCommitResetToken? resetToken,
    Set<int> forcePublishSlots = const <int>{},
  }) {
    _validatePatch(changes, reason: reason, allowProtected: false);
    // 只有本次显式提交的槽才能强制发布；调用方不能借它覆盖别的槽。
    if (!changes.keys.toSet().containsAll(forcePublishSlots)) {
      throw ArgumentError.value(
          forcePublishSlots, 'forcePublishSlots', '必须属于本次提交的 changes（$reason）');
    }
    return _enqueue(() async {
      final handle = _handle();
      if (!_hasResetToken(handle.state, resetToken)) {
        _throwIfBlocked(handle.state);
        await _recoverLocked(handle, throwOnFailure: true, publish: true);
        _throwIfBlocked(handle.state);
      }
      final base = await _readAuthoritative(handle, strict: false);
      return _commitOrdinaryLocked(
        handle,
        base: base,
        patch: changes,
        reason: reason,
        normalizeMerged: normalizeMerged,
        forcePublishSlots: forcePublishSlots,
      );
    }, resetToken: resetToken);
  }

  /// 提交由 [captureSnapshotDelta] 同步捕获的全量快照差量。
  ///
  /// 只给 `Appdata.updateSettings` 用：它保留了"改一个开关就写整份设置"的
  /// 既有调用面，但写盘时只落本次改动的槽，并强制把受保护三槽取最新权威。
  Future<void> commitCapturedSnapshot(
    Map<int, String> delta, {
    String reason = 'updateSettings',
    SettingsCommitResetToken? resetToken,
  }) {
    _validatePatch(delta, reason: reason, allowProtected: false);
    if (delta.isEmpty) return Future<void>.value();
    return _enqueue(() async {
      final handle = _handle();
      if (!_hasResetToken(handle.state, resetToken)) {
        _throwIfBlocked(handle.state);
        await _recoverLocked(handle, throwOnFailure: true, publish: true);
        _throwIfBlocked(handle.state);
      }
      final base = await _readAuthoritative(handle, strict: false);
      await _commitOrdinaryLocked(
        handle,
        base: base,
        patch: delta,
        reason: reason,
        normalizeMerged: null,
      );
    }, resetToken: resetToken);
  }

  /// 提交提示词标签族（180/181/182/183，旧 132/136/137/180）的变更，走
  /// prepare/commit 两阶段。
  ///
  /// 成功返回时：disk + prefs 都已是新三槽，`appdata.settings` 已发布合并结果，
  /// 本操作的 pending 记录已清理。调用方（`AiPromptTagSettingsController`）
  /// 只需 `notifyListeners()`，**不要**自己再写这三槽，否则会被更晚的提交覆盖。
  Future<void> commitPromptTagPatch(
    Map<int, String> changes, {
    String reason = 'promptTags',
    SettingsCommitResetToken? resetToken,
  }) {
    _validatePatch(changes, reason: reason, allowProtected: true);
    if (changes.isEmpty) return Future<void>.value();
    return _enqueue(() async {
      final handle = _handle();
      if (!_hasResetToken(handle.state, resetToken)) {
        _throwIfBlocked(handle.state);
        await _recoverLocked(handle, throwOnFailure: true, publish: true);
        _throwIfBlocked(handle.state);
      }
      await _commitPromptTagsLocked(handle, changes);
    }, resetToken: resetToken);
  }

  /// 读取当前权威设置（disk → prefs → live），返回**未按默认值补齐**以外的
  /// 真实数组（已补齐到默认长度，避免调用方到处判长度）。
  ///
  /// 入同一队列：会先等所有在飞提交结束，再恢复 pending，然后才读盘。因此
  /// 返回的绝不是"半提交"的中间态。导入导出在计算目标前缀前应当用它，而不是
  /// 自己读文件。
  Future<List<String>> readAuthoritativeSettings({
    SettingsCommitResetToken? resetToken,
  }) {
    return _enqueue(() async {
      final handle = _handle();
      if (!_hasResetToken(handle.state, resetToken)) {
        _throwIfBlocked(handle.state);
        await _recoverLocked(handle, throwOnFailure: true, publish: false);
        _throwIfBlocked(handle.state);
      }
      final authority = await _readAuthoritative(handle, strict: false);
      return List<String>.of(authority.values);
    }, resetToken: resetToken);
  }

  /// 恢复 pending 记录（幂等）。冷读、以及每个提交入队后都会先跑一次。
  ///
  /// 永久阻断（`retryable == false`）时直接抛出：布局迁移阻断是**语义层**损坏，
  /// 不是「把 journal 恢复掉就能解决」的问题；继续走 [_recoverLocked] 反而可能
  /// 在没有记录时把阻断清掉，或对同一份坏布局重复写盘。
  ///
  /// 可恢复的 journal 阻断（`retryable == true`，例如一次写失败后回滚未完成）
  /// 仍允许显式重试：磁盘上的 pending 记录正是重试所需的证据，恢复成功后
  /// [_recoverLocked] 会自行清除阻断。
  Future<void> recoverPending({SettingsCommitResetToken? resetToken}) {
    final state = _state();
    if (_hasResetToken(state, resetToken)) return Future<void>.value();
    final blocked = state.blocked;
    if (blocked != null && !blocked.retryable) {
      return Future<void>.error(_exceptionForBlocked(blocked));
    }
    return _enqueue(() async {
      final handle = _handle();
      await _recoverLocked(
        handle,
        throwOnFailure: true,
        publish: true,
        recoverOrdinaryRollback: true,
      );
    }, resetToken: resetToken);
  }

  /// 18 计划步骤 2.5（M4）：把旧布局 pending 记录（`format=1`、旧家族索引
  /// 132/136/137/180）就地升级为新布局（`format=2`、新家族索引 180/181/182/183）。
  ///
  /// ## 为什么每次启动都执行、为什么与「设置是否刚迁移」解耦
  ///
  /// 设置数组迁移与 journal 格式升级是**两次独立的写盘**，中间崩溃窗口无法消除：
  /// 设置文件已经原子写成新布局、而 journal 还是 v1 时进程被杀，下一次启动会命中
  /// 「设置已迁移 → 跳过迁移」分支。如果 journal 升级只挂在设置迁移分支里，这个
  /// 窗口就永远不会被修复——v1 记录被普通恢复路径按「只接受 v2」拒绝 → 每次启动
  /// 都永久阻断，标签族长期不可用。因此升级必须**每次启动无条件执行**，只以
  /// journal 自身的格式为条件；设置迁移是否发生与它无关。v2 记录直接 no-op
  /// （不重写），正常启动的成本只有一次存在性检查 + 读文件 + 内存解码。
  ///
  /// ## 崩溃窗口（M4，三种情况的最终状态）
  /// 1. 设置原子写成功、本方法执行**之前**被杀：下次启动设置命中当前章跳过迁移，
  ///    但本方法照常执行 → v1→v2 → 随后的 [recoverPending] 成功（不再走恢复失败
  ///    路径）。
  /// 2. 转换**写盘途中**被杀：[_writeRecord] 的 tmp + flush + rename 保证盘上要么
  ///    仍是完整 v1（下次重转），要么已是完整 v2（下次 no-op），不存在半截记录。
  /// 3. 转换完成、恢复之前被杀：v2 已就绪，启动后的正常恢复直接按新家族工作。
  ///
  /// ## 原子性与失败语义
  ///
  /// 读 → 解码（`allowLegacyLayout: true`）→ 逐键查 [kOldToNewSettingsSlot] → 校验
  /// 落点属于 [settingsPromptTagFamilySlots] 且旧/新键集一一对应 → 复用
  /// [_writeRecord] 的 tmp+flush+rename 原子写回。**失败（未知 format / 记录损坏 /
  /// 读写失败）由 [blockForLayoutMigration] 置永久阻断并抛出**，原记录与 tmp 现场
  /// 保留（不删、不改名、不猜）：下一次启动人工修复后会重新执行本方法，所以不存在
  /// 「转了一半」的盘面。**绝不按旧索引恢复**：旧家族编号在新布局对应完全不同的
  /// 语义槽，写错是不可逆的数据损坏。
  ///
  /// 调用契约：启动早期**单线程**调用，位于 `prepareSettingsLayout` 返回正常之后、
  /// 任何 [recoverPending] 与设置读盘/补齐之前；不得在运行期与提交并发调用。
  Future<void> upgradeJournalToNewLayout() async {
    final handle = _handle();
    if (handle.realPath == null) {
      // 数据目录没就绪：连 journal 路径都定位不到。与 [_writeRecord] 的降级语义
      // 一致（此时盘上也不可能有本进程写出的记录），直接 no-op。
      return;
    }
    _throwIfBlocked(handle.state);
    final path = _recordPath(handle);
    try {
      if (!await _fileOps.exists(path)) return;
      final raw = await _fileOps.readString(path);
      if (raw == null) return; // exists 与 read 之间被并发删除：视为无记录
      // 只 JSON 解码一次，再按 `format` 分派到**同一个**严格解码器：不复刻字段
      // 集合 / 键集校验，避免因版本分流分裂成两套解码逻辑（计划步骤 2.5）。
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const FormatException('提交记录顶层不是对象');
      }
      final map = Map<String, dynamic>.from(decoded);
      final format = map['format'];
      if (format == _PendingRecord.formatVersion) {
        // v2：完整解码校验通过即 no-op。**不重写**（字节与 mtime 都不动），
        // 保证「每次启动都执行」不会给正常启动叠加一次无意义的写盘窗口。
        _PendingRecord.tryDecode(map, allowLegacyLayout: false);
        return;
      }
      if (format != _PendingRecord.legacyFormatVersion) {
        throw FormatException('不支持的提交记录版本：$format');
      }
      final legacy = _PendingRecord.tryDecode(map, allowLegacyLayout: true)!;
      final upgraded = _upgradeLegacyJournalRecord(legacy);
      await _writeRecord(handle, upgraded);
      LogManager.addLog(
        LogLevel.info,
        'SettingsCommit',
        '提交记录已升级为新布局：${legacy.opId}'
            '（format ${_PendingRecord.legacyFormatVersion} → '
            '${_PendingRecord.formatVersion}；旧家族键 → 新家族键）',
      );
    } catch (error) {
      final detail = error is FormatException ? error.message : '$error';
      final exception = SettingsCommitException(
        '设置提交记录无法升级到新布局，已保留原记录并阻断全部设置写入：$detail',
        recoveryRequired: true,
        retryable: false,
        cause: error,
      );
      blockForLayoutMigration(exception);
      LogManager.addLog(LogLevel.error, 'SettingsCommit',
          'journal layout upgrade failed: $error');
      throw exception;
    }
  }

  /// 把一条**旧布局** pending 记录的全部槽位键从旧家族映射到新家族。
  ///
  /// 旧 132/136/137/180 在新布局分别落到 180/181/182/183，**不一一对应**；映射的
  /// 唯一来源是 [kOldToNewSettingsSlot]（旧索引 - [kSettingsLayoutPrefixLength]
  /// 查表），这里**不写第二份 132→180 之类的映射表**。逐键校验落点必须属于
  /// [settingsPromptTagFamilySlots] 且不重复：表一旦被改坏，宁可阻断也不能把旧值
  /// 写进非标签槽。解码阶段已保证 oldSlots/newSlots 键集相同，映射是纯函数，
  /// 因此两边的对应关系保持不变。
  _PendingRecord _upgradeLegacyJournalRecord(_PendingRecord legacy) {
    Map<int, String> mapSlots(Map<int, String> slots) {
      final mapped = <int, String>{};
      for (final entry in slots.entries) {
        final oldIndex = entry.key;
        final offset = oldIndex - kSettingsLayoutPrefixLength;
        if (offset < 0 || offset >= kOldToNewSettingsSlot.length) {
          throw FormatException(
              '旧布局提交记录的槽 $oldIndex 不在旧重排区 95..184，无法映射');
        }
        final newIndex = kOldToNewSettingsSlot[offset];
        if (!settingsPromptTagFamilySlots.contains(newIndex)) {
          throw FormatException(
              '旧布局提交记录的槽 $oldIndex 映射到新槽 $newIndex，不属于标签族');
        }
        if (mapped.containsKey(newIndex)) {
          throw FormatException(
              '旧布局提交记录的槽 $oldIndex 重复映射到新槽 $newIndex');
        }
        mapped[newIndex] = entry.value;
      }
      return mapped;
    }

    final oldSlots = mapSlots(legacy.oldSlots);
    final newSlots = mapSlots(legacy.newSlots);
    if (oldSlots.length != newSlots.length ||
        !oldSlots.keys.toSet().containsAll(newSlots.keys)) {
      throw const FormatException('旧布局提交记录的 oldSlots/newSlots 映射后不再一一对应');
    }
    // digest 是整份合并结果的 sha256，与槽位键的布局无关，原样保留。
    return _PendingRecord(
      opId: legacy.opId,
      phase: legacy.phase,
      oldSlots: oldSlots,
      newSlots: newSlots,
      digest: legacy.digest,
      createdAt: legacy.createdAt,
    );
  }

  /// 恢复失败时，把"可证明已提交"的三槽值覆盖到给定数组上。
  ///
  /// 用途只有一个：冷读发现 pending 恢复失败时，**不能**把盘上"标签写到一半"的
  /// 三槽直接交给标签控制器当成功状态。这里给出的是协议上唯一有依据的取值——
  /// 记录阶段为 `prepared`（没有 commit 决定）时是**旧槽**，为 `committed` 时是
  /// **新槽**；pending 记录仍然保留，等下次恢复。
  ///
  /// 同步、不碰队列：冷读路径已经先 `await recoverPending()`，此时调用不会与
  /// 队列内的写入交错。没有恢复失败时原样返回 [values]。
  List<String> applyProvisionalProtectedSlots(List<String> values) {
    final provisional = _state().provisional;
    if (provisional == null || provisional.isEmpty) return values;
    final result = List<String>.of(values);
    provisional.forEach((slot, value) {
      while (result.length <= slot) {
        result.add('');
      }
      result[slot] = value;
    });
    return result;
  }

  /// 等待当前队列排空。不会等待调用之后新入队的操作；不要在队列内部调用。
  Future<void> settle() => _state().tail;

  /// 应用重置专用：先恢复并清理可证明的设置 journal，再在完整 callback 期间
  /// 拒绝普通设置写入。未知记录或残留 temp 会在任何重置破坏前阻断。
  Future<void> resetForAppDataClear({
    Future<void> Function(SettingsCommitResetToken token)? duringReset,
  }) {
    final state = _state();
    if (state.resetScheduled || state.resetting) {
      return Future<void>.error(
        SettingsCommitException('设置重置已在进行中', recoveryRequired: true),
      );
    }
    state.resetRequested = true;
    state.resetScheduled = true;
    final reset = _enqueue(() async {
      final handle = _handle();
      final currentState = handle.state;
      currentState.resetting = true;
      final token = SettingsCommitResetToken._(currentState);
      try {
        await _recoverLocked(
          handle,
          throwOnFailure: true,
          publish: true,
          recoverOrdinaryRollback: true,
        );
        final realPath = handle.realPath;
        if (realPath != null) {
          final path = _recordPath(handle);
          try {
            if (await _fileOps.exists(path) ||
                await _fileOps.exists('$path.tmp')) {
              throw SettingsCommitException(
                '设置重置前仍有未确认的提交记录，未执行重置',
                recoveryRequired: true,
                retryable: false,
              );
            }
          } catch (error) {
            final exception = error is SettingsCommitException
                ? error
                : SettingsCommitException(
                    '无法确认设置提交记录是否已清理，未执行重置：$error',
                    recoveryRequired: true,
                    cause: error,
                  );
            currentState.blocked = exception;
            currentState.protectedSlotsUnknown = true;
            currentState.provisional = null;
            throw exception;
          }
        }

        await duringReset?.call(token);
        await _deleteTmp(handle);
        currentState.published = null;
        currentState.snapshotBaseline = null;
        currentState.pendingSnapshotDelta.clear();
        currentState.blocked = null;
        currentState.resetFailure = null;
        currentState.ordinaryRollback = null;
        currentState.provisional = null;
        currentState.protectedSlotsUnknown = false;
      } finally {
        currentState.resetting = false;
      }
    }, allowResetRequest: true);
    return reset.then<void>(
      (_) {
        state.resetScheduled = false;
        state.resetRequested = false;
      },
      onError: (Object error, StackTrace stack) {
        state.resetScheduled = false;
        state.resetFailure = SettingsCommitException(
          '设置重置失败，需显式重试重置：$error',
          recoveryRequired: true,
          cause: error,
        );
        state.resetRequested = true;
        Error.throwWithStackTrace(error, stack);
      },
    );
  }

  // ── 普通补丁 ─────────────────────────────────────────────────────────────

  Future<SettingsCommitReport> _commitOrdinaryLocked(
    _PathHandle handle, {
    required _Authority base,
    required Map<int, String> patch,
    required String reason,
    required void Function(List<String> merged)? normalizeMerged,
    Set<int> forcePublishSlots = const <int>{},
  }) async {
    // `merged` 是**新建**数组：调用方的 patch 与协调器读到的权威都不会被回调
    // 就地改写。回调只影响这一次提交的内容。
    final merged = _padValues(_applyPatch(base.values, patch), handle);
    if (normalizeMerged != null) {
      normalizeMerged(merged);
      // 机械保护：回调是"纯值归一化"的扩展点，**不是**受保护三槽的写权限。
      // 无论它是有意还是无意改了受保护三槽（180/182/183），都在写盘之前硬失败
      // ——此时 disk/prefs/live 一个字节都没动，调用方拿到 ArgumentError 可以
      // 立即修正。
      _assertProtectedSlotsUnchanged(base.values, merged, reason);
    }
    final changed = _diffSlots(base.values, merged);
    if (changed.isEmpty) {
      // 没有任何字段变化：不写盘、不碰 prefs。改动前这里会整份重写，
      // 但"写一遍一样的内容"除了放大覆盖窗口没有任何收益。
      _rememberPublished(handle, base.values);
      _acknowledgeSnapshotDelta(handle.state, base.values);
      return SettingsCommitReport(
        base: List<String>.of(base.values),
        merged: List<String>.of(merged),
        changedSlots: changed,
      );
    }
    try {
      _stage(handle, SettingsCommitStage.beforeDiskReplace);
      await _writeSettingsAtomic(handle, merged);
      _stage(handle, SettingsCommitStage.afterDiskReplace);
      _stage(handle, SettingsCommitStage.beforePrefsMirror);
      await _mirrorPrefs(merged);
      _stage(handle, SettingsCommitStage.afterPrefsMirror);
    } on SettingsCommitSimulatedCrash {
      rethrow;
    } catch (error) {
      final restored = await _restoreSlotsLocked(handle, base.values, changed);
      if (!restored) {
        // 普通补丁没有持久 journal；保留本进程的回滚依据，必须显式恢复成功
        // 才放行下一次提交，不能因 pending.json 不存在就丢掉这份证据。
        handle.state.ordinaryRollback = _OrdinaryRollback(base.values, changed);
        final exception = SettingsCommitException(
          '设置写入失败且回滚未完成，请重试恢复：$error',
          recoveryRequired: true,
          cause: error,
        );
        handle.state.blocked = exception;
        LogManager.addLog(LogLevel.error, 'SettingsCommit',
            'commit($reason) failed and rollback failed: $error');
        throw exception;
      }
      LogManager.addLog(LogLevel.error, 'SettingsCommit',
          'commit($reason) failed, slots rolled back: $error');
      throw SettingsCommitException('设置保存失败：$error', cause: error);
    }
    _stage(handle, SettingsCommitStage.beforePublishLive);
    _publishMerged(handle, base.values, merged,
        forcePublishSlots: forcePublishSlots);
    _rememberPublished(handle, merged);
    _acknowledgeSnapshotDelta(handle.state, merged);
    return SettingsCommitReport(
      base: List<String>.of(base.values),
      merged: List<String>.of(merged),
      changedSlots: changed,
    );
  }

  /// 只回滚 [slots]：把权威数组里这些槽改回 [oldValues] 的取值，其它字段保留
  /// 当前值（也就是别人已成功的写入）。
  Future<bool> _restoreSlotsLocked(
    _PathHandle handle,
    List<String> oldValues,
    Iterable<int> slots, {
    bool requireExistingAuthority = false,
  }) async {
    try {
      if (requireExistingAuthority &&
          handle.realPath != null &&
          !await _fileOps.exists(handle.realPath!)) {
        throw StateError('回滚恢复缺少权威设置文件');
      }
      final current = await _readAuthoritative(
        handle,
        strict: requireExistingAuthority,
      );
      final restored = List<String>.of(current.values);
      for (final slot in slots) {
        // 槽在旧快照里不存在时，`_slotAt` 返回空串：这与"补齐到默认长度后该槽
        // 为空"是同一语义，不会凭空造出一个有值的槽。
        _setSlot(restored, slot, _slotAt(oldValues, slot));
      }
      if (_diffSlots(current.values, restored).isEmpty) {
        // 盘上本来就是旧值（写根本没发生）：只需要把镜像核对一遍。
        await _mirrorPrefs(current.values);
        return true;
      }
      await _writeSettingsAtomic(handle, restored);
      await _mirrorPrefs(restored);
      _rememberPublished(handle, restored);
      return true;
    } catch (error) {
      LogManager.addLog(LogLevel.error, 'SettingsCommit',
          'rollback of slots $slots failed: $error');
      return false;
    }
  }

  // ── 标签提交（prepare / commit 两阶段）────────────────────────────────────

  Future<void> _commitPromptTagsLocked(
    _PathHandle handle,
    Map<int, String> changes,
  ) async {
    if (handle.realPath == null) {
      throw SettingsCommitException('设置存储路径尚未就绪，标签暂不能提交');
    }
    final base = await _readAuthoritative(handle, strict: true);
    final affected = changes.keys.toList()..sort();
    final oldSlots = <int, String>{
      for (final slot in affected) slot: _slotAt(base.values, slot),
    };
    final merged = _padValues(_applyPatch(base.values, changes), handle);
    final newSlots = <int, String>{
      for (final slot in affected) slot: _slotAt(merged, slot),
    };
    final record = _PendingRecord(
      opId: _newOpId(handle.state),
      phase: _PendingPhase.prepared,
      oldSlots: oldSlots,
      newSlots: newSlots,
      digest: _digest(merged),
      createdAt: DateTime.now().toIso8601String(),
    );

    try {
      _stage(handle, SettingsCommitStage.prepareWriting);
      await _writeRecord(handle, record);
      _stage(handle, SettingsCommitStage.prepared);
    } on SettingsCommitSimulatedCrash {
      rethrow;
    } catch (error) {
      var restored = false;
      try {
        // rename 可能已经完成后才报错，不能仅凭 Future 失败判断 prepare 未持久化。
        final durable = await _readRecord(handle);
        if (durable == null) {
          // 尚未触及 settings/prefs/live；只清本操作可识别的临时记录。
          restored = await _deletePrepareTempIfOwned(handle, record.opId);
          if (!restored) {
            handle.state.protectedSlotsUnknown = true;
          }
        } else if (durable.opId == record.opId &&
            durable.phase == _PendingPhase.prepared) {
          restored = await _rollbackPreparedLocked(handle, durable);
          if (!restored) handle.state.provisional = durable.oldSlots;
        } else if (durable.opId == record.opId &&
            durable.phase == _PendingPhase.committed) {
          handle.state.protectedSlotsUnknown = false;
          handle.state.provisional = durable.newSlots;
        } else {
          handle.state.protectedSlotsUnknown = true;
          handle.state.provisional = null;
        }
        // 外来记录或无法辨认的临时记录保留现场，绝不按旧槽撤销。
      } catch (recoveryError) {
        handle.state.protectedSlotsUnknown = true;
        handle.state.provisional = null;
        LogManager.addLog(LogLevel.error, 'SettingsCommit',
            'prepare ${record.opId} recovery failed: $recoveryError');
      }
      final exception = SettingsCommitException(
        restored ? '提示词标签准备失败：$error' : '提示词标签准备失败且恢复未完成：$error',
        opId: record.opId,
        recoveryRequired: !restored,
        cause: error,
      );
      if (!restored) handle.state.blocked = exception;
      throw exception;
    }

    try {
      _stage(handle, SettingsCommitStage.beforeDiskReplace);
      await _writeSettingsAtomic(handle, merged);
      _stage(handle, SettingsCommitStage.afterDiskReplace);
      _stage(handle, SettingsCommitStage.beforePrefsMirror);
      await _mirrorPrefs(merged);
      _stage(handle, SettingsCommitStage.afterPrefsMirror);
      _stage(handle, SettingsCommitStage.beforeCommitDecision);
      await _writeRecord(handle, record.asCommitted());
      _stage(handle, SettingsCommitStage.afterCommitDecision);
    } on SettingsCommitSimulatedCrash {
      // 模拟进程死亡：不清理、不回滚，记录留在盘上等重启恢复。
      rethrow;
    } catch (error) {
      final state = handle.state;
      _PendingRecord? durable;
      try {
        durable = await _readRecord(handle);
      } catch (recoveryError) {
        state.protectedSlotsUnknown = true;
        state.provisional = null;
        final exception = SettingsCommitException(
          '提示词标签提交结果未知，提交记录无法确认：$error',
          opId: record.opId,
          recoveryRequired: true,
          cause: recoveryError,
        );
        state.blocked = exception;
        throw exception;
      }
      if (durable == null || durable.opId != record.opId) {
        state.protectedSlotsUnknown = true;
        state.provisional = null;
        final exception = SettingsCommitException(
          '提示词标签提交结果未知，提交记录缺失或属于其他操作：$error',
          opId: record.opId,
          recoveryRequired: true,
          cause: error,
        );
        state.blocked = exception;
        throw exception;
      }
      if (durable.phase == _PendingPhase.committed) {
        try {
          await _rollForwardCommittedLocked(handle, durable);
          LogManager.addLog(LogLevel.warning, 'SettingsCommit',
              'prompt tags ${record.opId} committed durably after an IO error');
          return;
        } catch (recoveryError) {
          state.protectedSlotsUnknown = false;
          state.provisional = durable.newSlots;
          final exception = SettingsCommitException(
            '提示词标签已提交，前滚恢复尚未完成：$recoveryError',
            opId: record.opId,
            recoveryRequired: true,
            cause: recoveryError,
          );
          state.blocked = exception;
          throw exception;
        }
      }

      final rolledBack = await _rollbackPreparedLocked(handle, durable);
      if (!rolledBack) {
        state.protectedSlotsUnknown = false;
        state.provisional = durable.oldSlots;
        final exception = SettingsCommitException(
          '提示词标签提交失败且恢复未完成，请重试恢复：$error',
          opId: record.opId,
          recoveryRequired: true,
          cause: error,
        );
        state.blocked = exception;
        LogManager.addLog(LogLevel.error, 'SettingsCommit',
            'prompt tags ${record.opId} failed and rollback failed: $error');
        throw exception;
      }
      LogManager.addLog(LogLevel.error, 'SettingsCommit',
          'prompt tags ${record.opId} failed, slots rolled back: $error');
      throw SettingsCommitException(
        '提示词标签保存失败：$error',
        opId: record.opId,
        cause: error,
      );
    }

    _stage(handle, SettingsCommitStage.beforePublishLive);
    _publishMerged(handle, base.values, merged);
    _rememberPublished(handle, merged);
    _stage(handle, SettingsCommitStage.beforeRecordCleanup);
    final cleaned = await _deleteRecord(handle, expectedOpId: record.opId);
    if (!cleaned) {
      // 提交决定已确立：记录留着只会让下次恢复"按已提交重新写一遍三槽"，
      // 结果与新值一致，因此这里只记日志，不当失败、不重补标签。
      LogManager.addLog(LogLevel.warning, 'SettingsCommit',
          'committed prompt tags ${record.opId} left a stale record');
    }
    _stage(handle, SettingsCommitStage.afterRecordCleanup);
  }

  Future<void> _rollForwardCommittedLocked(
    _PathHandle handle,
    _PendingRecord record,
  ) async {
    final current = await _readAuthoritative(handle, strict: true);
    final merged = List<String>.of(current.values);
    record.newSlots.forEach((slot, value) => _setSlot(merged, slot, value));
    final padded = _padValues(merged, handle);
    if (_diffSlots(current.values, padded).isNotEmpty) {
      await _writeSettingsAtomic(handle, padded);
    }
    _publishMerged(handle, current.values, padded);
    await _mirrorPrefs(padded);
    _rememberPublished(handle, padded);
    handle.state.blocked = null;
    handle.state.provisional = null;
    handle.state.protectedSlotsUnknown = false;
    // Keep the committed record: a later explicit recovery confirms and cleans it.
  }

  /// commit 决定之前失败：按**旧槽**恢复，且与最新其它字段合并。
  Future<bool> _rollbackPreparedLocked(
    _PathHandle handle,
    _PendingRecord record,
  ) async {
    try {
      final current = await _readAuthoritative(handle, strict: true);
      final restored = List<String>.of(current.values);
      record.oldSlots.forEach((slot, value) => _setSlot(restored, slot, value));
      final padded = _padValues(restored, handle);
      if (_diffSlots(current.values, padded).isNotEmpty) {
        await _writeSettingsAtomic(handle, padded);
      }
      await _mirrorPrefs(padded);
      _rememberPublished(handle, padded);
      if (!await _deleteRecord(handle, expectedOpId: record.opId)) {
        throw StateError('prepared 提交记录仍未清理');
      }
      return true;
    } catch (error) {
      LogManager.addLog(LogLevel.error, 'SettingsCommit',
          'rollback of ${record.opId} failed: $error');
      return false;
    }
  }

  // ── pending 恢复 ────────────────────────────────────────────────────────

  /// 恢复盘上的 pending 记录。
  ///
  /// - `prepared`：commit 决定没落盘 → 按**旧槽**恢复（丢弃未提交的标签改动）。
  /// - `committed`：commit 决定已落盘 → 按**新槽**恢复（清理失败/镜像落后）。
  ///
  /// 两种情况都与最新其它字段合并，并且总会重新核对 prefs 镜像。恢复失败时
  /// 保留记录、把协调器置为阻断态并抛错——不假装回滚成功。
  Future<void> _recoverLocked(
    _PathHandle handle, {
    required bool throwOnFailure,
    required bool publish,
    bool recoverOrdinaryRollback = false,
  }) async {
    final state = handle.state;
    if (state.ordinaryRollback != null && !recoverOrdinaryRollback) {
      _throwIfBlocked(state);
    }
    _PendingRecord? record;
    try {
      record = handle.realPath == null ? null : await _readRecord(handle);
    } catch (error) {
      final exception = error is SettingsCommitException
          ? error
          : SettingsCommitException(
              '无法确认设置提交记录，未继续写入：$error',
              recoveryRequired: true,
              retryable: false,
              cause: error,
            );
      state.blocked = exception;
      state.provisional = null;
      state.protectedSlotsUnknown = true;
      LogManager.addLog(LogLevel.error, 'SettingsCommit',
          'pending record could not be read or decoded: $error');
      if (throwOnFailure) throw exception;
      return;
    }
    final rollback = state.ordinaryRollback;
    if (rollback != null) {
      // 同路径队列被阻断后不应有另一份 journal；遇到相互冲突的依据保留现场。
      if (record != null ||
          !await _restoreSlotsLocked(
            handle,
            rollback.values,
            rollback.slots,
            requireExistingAuthority: true,
          )) {
        _throwIfBlocked(state);
      }
      state.ordinaryRollback = null;
      state.blocked = null;
    }
    if (record == null) {
      // 无 journal 不代表恢复成功。没有本次失败的可验证恢复依据时保持阻断。
      _throwIfBlocked(state);
      state.protectedSlotsUnknown = false;
      state.provisional = null;
      await _deleteTmp(handle);
      return;
    }
    state.protectedSlotsUnknown = false;
    try {
      final target = record.phase == _PendingPhase.committed
          ? record.newSlots
          : record.oldSlots;
      final current = await _readAuthoritative(handle, strict: true);
      final merged = List<String>.of(current.values);
      target.forEach((slot, value) => _setSlot(merged, slot, value));
      final padded = _padValues(merged, handle);
      final changed = _diffSlots(current.values, padded);
      if (changed.isNotEmpty) {
        await _writeSettingsAtomic(handle, padded);
        if (publish) _publishMerged(handle, current.values, padded);
      }
      await _mirrorPrefs(padded);
      if (!await _deleteRecord(handle, expectedOpId: record.opId)) {
        state.protectedSlotsUnknown = true;
        state.provisional = null;
        throw SettingsCommitException(
          '设置恢复已应用，但提交记录仍未清理',
          opId: record.opId,
          recoveryRequired: true,
        );
      }
      _rememberPublished(handle, padded);
      state.blocked = null;
      state.provisional = null;
      state.protectedSlotsUnknown = false;
      _stage(handle, SettingsCommitStage.afterRecovery);
    } on SettingsCommitSimulatedCrash {
      rethrow;
    } catch (error) {
      final exception = SettingsCommitException(
        '有待恢复的设置提交尚未完成：$error',
        opId: record.opId,
        recoveryRequired: true,
        cause: error,
      );
      state.blocked = exception;
      if (!state.protectedSlotsUnknown) {
        // 合法记录的阶段是旧/新槽唯一可证明的依据。
        state.provisional = record.phase == _PendingPhase.committed
            ? record.newSlots
            : record.oldSlots;
      }
      LogManager.addLog(LogLevel.error, 'SettingsCommit',
          'pending recovery of ${record.opId} failed: $error');
      if (throwOnFailure) throw exception;
    }
  }

  void _throwIfBlocked(_PathState state) {
    final blocked = state.blocked;
    if (blocked == null) return;
    throw _exceptionForBlocked(blocked);
  }

  /// 把已落地的阻断态包装成对调用方抛出的异常（保留 retryable 语义）。
  ///
  /// `recoveryRequired: true` 对 journal 阻断是事实；对布局阻断则是提醒调用方
  /// 该路径不走普通重试，唯一放行方式是人工修复磁盘后重启。
  SettingsCommitException _exceptionForBlocked(
    SettingsCommitException blocked,
  ) {
    return SettingsCommitException(
      blocked.message,
      opId: blocked.opId,
      recoveryRequired: true,
      retryable: blocked.retryable,
      cause: blocked.cause,
    );
  }

  // ── 队列 ────────────────────────────────────────────────────────────────

  void _assertResetAccess(
    _PathState state,
    SettingsCommitResetToken? resetToken,
  ) {
    if (resetToken != null) {
      if (!_hasResetToken(state, resetToken)) {
        throw ArgumentError('设置重置 token 无效或已过期');
      }
      return;
    }
    if (state.resetRequested || state.resetting) {
      throw SettingsCommitException('设置重置期间拒绝普通设置操作');
    }
  }

  bool _hasResetToken(
    _PathState state,
    SettingsCommitResetToken? resetToken,
  ) =>
      resetToken != null &&
      state.resetting &&
      identical(resetToken._owner, state);

  Future<T> _enqueue<T>(
    Future<T> Function() action, {
    SettingsCommitResetToken? resetToken,
    bool allowResetRequest = false,
  }) {
    final state = _state();
    if (resetToken != null) {
      if (!_hasResetToken(state, resetToken)) {
        return Future<T>.error(ArgumentError('设置重置 token 无效或已过期'));
      }
      return Future<T>.sync(action);
    }
    if ((state.resetRequested || state.resetting) && !allowResetRequest) {
      return Future<T>.error(
        SettingsCommitException('设置重置期间拒绝普通设置操作'),
      );
    }
    final completer = Completer<T>();
    final previous = state.tail;
    state.tail = completer.future.then<void>(
      (T _) {},
      onError: (Object _, StackTrace __) {},
    );
    previous.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  // ── 路径与文件 ───────────────────────────────────────────────────────────

  _PathState _state() => _handle().state;

  _PathHandle _handle() {
    String? realPath;
    try {
      final raw = _settingsPath();
      if (raw.isNotEmpty) realPath = File(raw).absolute.path;
    } catch (_) {
      // App.dataPath 还没就绪：降级为"只写 prefs + 发布 live"，与改动前
      // 那种"磁盘写失败但设置仍生效"的行为一致，不把设置写入升级成崩溃。
      realPath = null;
    }
    final key = realPath == null
        ? '<unbound>'
        : (Platform.isWindows ? realPath.toLowerCase() : realPath);
    return _PathHandle(
      realPath: realPath,
      state: _pathStates.putIfAbsent(key, _PathState.new),
    );
  }

  /// pending 记录所在目录。放在 settings 同级，保证与权威文件同一个受管根，
  /// 不会因为根切换/清理策略不同而丢记录。
  String _recordDirectory(_PathHandle handle) =>
      '${File(handle.realPath!).parent.path}${Platform.pathSeparator}settings_commit';

  String _recordPath(_PathHandle handle) =>
      '${_recordDirectory(handle)}${Platform.pathSeparator}pending.json';

  String _tmpPath(_PathHandle handle) => '${handle.realPath!}.tmp';

  Future<void> _writeSettingsAtomic(
    _PathHandle handle,
    List<String> values,
  ) async {
    final path = handle.realPath;
    if (path == null) return;
    final tmp = _tmpPath(handle);
    await _fileOps.ensureDirectory(File(path).parent.path);
    // 先写临时文件并 flush，再同目录 rename 覆盖：任何时刻 settings 都是
    // 完整的旧内容或完整的新内容，不会出现半截 JSON。
    await _fileOps.writeString(tmp, jsonEncode(values));
    await _fileOps.replaceFile(from: tmp, to: path);
  }

  Future<void> _writeRecord(_PathHandle handle, _PendingRecord record) async {
    if (handle.realPath == null) return;
    final dir = _recordDirectory(handle);
    await _fileOps.ensureDirectory(dir);
    final path = _recordPath(handle);
    final tmp = '$path.tmp';
    await _fileOps.writeString(tmp, jsonEncode(record.toJson()));
    await _fileOps.replaceFile(from: tmp, to: path);
  }

  /// 返回是否干净地删掉了记录（不存在也算成功）。
  Future<bool> _deleteRecord(
    _PathHandle handle, {
    String? expectedOpId,
  }) async {
    if (handle.realPath == null) return true;
    final path = _recordPath(handle);
    try {
      if (expectedOpId != null) {
        final durable = await _readRecord(handle);
        if (durable != null && durable.opId != expectedOpId) return false;
        if (!await _deletePrepareTempIfOwned(handle, expectedOpId)) {
          return false;
        }
        await _fileOps.delete(path);
        return true;
      }
      await _fileOps.delete(path);
      await _fileOps.delete('$path.tmp');
      return true;
    } catch (error) {
      LogManager.addLog(LogLevel.warning, 'SettingsCommit',
          'failed to delete pending record: $error');
      return false;
    }
  }

  /// 临时记录也核对属主；内容残缺或属于别的操作时留证，不猜测删除。
  ///
  /// 临时记录按**当前格式**（v2）解码，不启用 `allowLegacyLayout`：v1 临时记录
  /// 无法证明它按哪套布局写入（也可能是别的进程留下的），保留比误删安全；旧格
  /// 式 pending.json 的正式转换见
  /// [SettingsCommitCoordinator.upgradeJournalToNewLayout]。
  Future<bool> _deletePrepareTempIfOwned(
    _PathHandle handle,
    String opId,
  ) async {
    if (handle.realPath == null) return true;
    final path = '${_recordPath(handle)}.tmp';
    try {
      final raw = await _fileOps.readString(path);
      if (raw == null) return true;
      final temporary =
          _PendingRecord.tryDecode(raw, allowLegacyLayout: false);
      if (temporary == null || temporary.opId != opId) return false;
      await _fileOps.delete(path);
      return true;
    } catch (error) {
      LogManager.addLog(LogLevel.warning, 'SettingsCommit',
          'prepare temporary record preserved: $error');
      return false;
    }
  }

  Future<void> _deleteTmp(_PathHandle handle) async {
    if (handle.realPath == null) return;
    try {
      await _fileOps.delete(_tmpPath(handle));
    } catch (_) {}
  }

  /// 读取盘上的 pending 记录；**只接受新布局 v2**。
  ///
  /// 旧布局 v1 记录会在这里抛 [FormatException]（`allowLegacyLayout: false`），
  /// 由调用方转成永久阻断——这正是「恢复路径绝不按旧索引恢复」的实现点。v1 的
  /// 唯一放行通道是启动早期的
  /// [SettingsCommitCoordinator.upgradeJournalToNewLayout]。
  Future<_PendingRecord?> _readRecord(_PathHandle handle) async {
    if (handle.realPath == null) return null;
    final path = _recordPath(handle);
    if (!await _fileOps.exists(path)) return null;
    final raw = await _fileOps.readString(path);
    if (raw == null) return null;
    try {
      return _PendingRecord.tryDecode(raw, allowLegacyLayout: false);
    } on FormatException catch (error) {
      // 记录本身损坏时不能猜：保守起见按"有未完成操作"处理，交给用户重试，
      // 而不是当它不存在继续写盘。
      throw SettingsCommitException(
        '设置提交记录损坏，未继续写入：${error.message}',
        recoveryRequired: true,
        retryable: false,
        cause: error,
      );
    }
  }

  Future<void> _mirrorPrefs(List<String> values) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setStringList('settings', values)) {
      // 与改动前同一条错误文案：调用方/测试已经按这句断言。
      throw StateError('设置保存失败');
    }
  }

  /// 读权威数组。
  ///
  /// [strict] 为 true（标签提交、pending 恢复）时，settings 文件结构损坏直接
  /// 失败，绝不覆盖原文；为 false（普通补丁、导入）时把损坏文件改名留证，再回退
  /// prefs/live 继续修复——否则一个坏文件会让"改一个开关"永久失败。
  Future<_Authority> _readAuthoritative(
    _PathHandle handle, {
    required bool strict,
  }) async {
    final path = handle.realPath;
    List<String>? values;
    if (path != null) {
      String? raw;
      try {
        if (await _fileOps.exists(path)) {
          raw = await _fileOps.readString(path);
        }
      } catch (error) {
        throw SettingsCommitException('无法读取设置文件：$error', cause: error);
      }
      if (raw != null) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is! List) {
            throw const FormatException('设置文件顶层不是数组');
          }
          values = decoded.map((item) => item?.toString() ?? '').toList();
        } on FormatException catch (error) {
          if (strict) {
            throw SettingsCommitException(
              '设置文件内容损坏，未覆盖原文：${error.message}',
              retryable: false,
              cause: error,
            );
          }
          await _quarantineCorruptSettings(handle);
        }
      }
    }
    // 普通保存遵循布局迁移的空数组语义。直接补齐 [] 会把默认空版本章
    // 写进当前长度的数组，导致下一次冷读被布局保护拦截。
    if (values == null || (!strict && values.isEmpty)) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final mirror = prefs.getStringList('settings');
        if (mirror != null) values = List<String>.of(mirror);
      } catch (_) {
        // prefs 不可用时继续回退 live；磁盘仍是权威，镜像缺失不影响正确性。
      }
    }
    if (values == null || (!strict && values.isEmpty)) {
      if (strict) {
        values = List<String>.of(_readLive());
      } else {
        // 磁盘与镜像都不存在（全新安装）。权威必须是**默认布局 + live 的版本章**，
        // 不能回退 live：回退 live 会让 base 已经包含本次改动，`merged` 与 base
        // 无差异 → `changed` 为空 → 早退不写盘，磁盘永远没有 settings 文件；
        // 用户改的设置只活在内存里，重启即丢（2026-11-29 正式版反馈）。
        //
        // 版本章必须取 live：`base.dart` 的默认数组 226 是未盖章的 `''`，而布局
        // 迁移模块已在 live 上盖好当前章；直接用默认数组写盘会让下次启动判读成
        // 「未盖章」→ 永久阻断（18 计划 §6.2 表第 7 行 / S6）。
        final live = _readLive();
        final defaults = _defaultsProvider?.call();
        if (defaults == null) {
          values = List<String>.of(live);
        } else {
          values = List<String>.of(defaults);
          if (live.length > kSettingsLayoutVersionSlot &&
              values.length > kSettingsLayoutVersionSlot) {
            values[kSettingsLayoutVersionSlot] =
                live[kSettingsLayoutVersionSlot];
          }
        }
      }
    }
    return _Authority(_padValues(values, handle));
  }

  /// 结构损坏的 settings 文件改名留证，避免被后续写入直接覆盖掉。
  Future<void> _quarantineCorruptSettings(_PathHandle handle) async {
    final path = handle.realPath;
    if (path == null) return;
    try {
      final stamp = DateTime.now().toIso8601String().replaceAll(':', '-');
      await _fileOps.replaceFile(from: path, to: '$path.corrupt-$stamp');
      LogManager.addLog(LogLevel.error, 'SettingsCommit',
          'settings file was corrupt; preserved as settings.corrupt-$stamp');
    } catch (error) {
      LogManager.addLog(LogLevel.error, 'SettingsCommit',
          'settings file corrupt and could not be preserved: $error');
    }
  }

  // ── 合并 / 发布 / 校验 ───────────────────────────────────────────────────

  List<String> _applyPatch(List<String> base, Map<int, String> patch) {
    final merged = List<String>.of(base);
    patch.forEach((slot, value) => _setSlot(merged, slot, value));
    return merged;
  }

  void _setSlot(List<String> values, int index, String value) {
    while (values.length <= index) {
      values.add('');
    }
    values[index] = value;
  }

  String _slotAt(List<String> values, int index) =>
      index >= 0 && index < values.length ? values[index] : '';

  List<String> _padValues(List<String> values, _PathHandle handle) {
    final defaults = _defaultsProvider?.call();
    if (defaults == null || values.length >= defaults.length) return values;
    return <String>[...values, ...defaults.skip(values.length)];
  }

  Set<int> _diffSlots(List<String> before, List<String> after) {
    final changed = <int>{};
    final length = before.length > after.length ? before.length : after.length;
    for (var i = 0; i < length; i++) {
      final left = i < before.length ? before[i] : null;
      final right = i < after.length ? after[i] : null;
      if (left != right) changed.add(i);
    }
    return changed;
  }

  /// 把 [merged] 的**变化部分**发布到 live。
  ///
  /// 刻意不整份替换：`updateSettings` 常在"改完就调、调用方不 await"的路径上，
  /// 整份发布会把调用之后才改的下一个字段抹回旧值。只发布相对权威真正变了的
  /// 槽 + 受保护三槽（它们以权威为准），其余 live 值原样保留，等下一次提交带走。
  ///
  /// 就地修改 live 列表（`appdata.settings` 是同一个引用，UI 读取不需要重新赋值）；
  /// live 比权威短时先补齐长度，保证"补齐到默认长度"这件事也落到 live 上。
  ///
  /// [forcePublishSlots] 只供显式覆盖本地未保存改动的调用方（如合并切根）使用：
  /// 这些槽即使还有不同的 pending 值也以本次已落盘的权威为准，并丢弃旧 pending。
  void _publishMerged(
    _PathHandle handle,
    List<String> base,
    List<String> merged, {
    Set<int> forcePublishSlots = const <int>{},
  }) {
    final state = handle.state;
    final live = _readLive();
    final originalLength = live.length;
    final snapshotBaseline = state.snapshotBaseline;
    if (live.length < merged.length) {
      live.addAll(merged.skip(live.length));
    }
    for (var i = 0; i < merged.length; i++) {
      final protected = settingsProtectedTagSlots.contains(i);
      final changed = i >= base.length || base[i] != merged[i];
      if (!protected && !changed) continue;

      final changedLocallyDuringCommit = originalLength > i &&
          snapshotBaseline != null &&
          (i >= snapshotBaseline.length || snapshotBaseline[i] != live[i]);
      final pendingValue = state.pendingSnapshotDelta[i];
      final hasDifferentPendingValue =
          pendingValue != null && pendingValue != merged[i];
      final forcePublish = forcePublishSlots.contains(i);
      if (!protected &&
          !forcePublish &&
          (changedLocallyDuringCommit || hasDifferentPendingValue)) {
        continue;
      }
      live[i] = merged[i];
      // 强制发布的槽以本次已落盘的权威为准，并丢弃它之前的本地 pending 差量，
      // 否则旧的 pending 会在后续 updateSettings 时被当作新改动写回磁盘。
      if (forcePublish) state.pendingSnapshotDelta.remove(i);
      if (snapshotBaseline != null) _setSlot(snapshotBaseline, i, merged[i]);
    }
  }

  void _acknowledgeSnapshotDelta(_PathState state, List<String> values) {
    state.pendingSnapshotDelta.removeWhere(
      (slot, value) => _slotAt(values, slot) == value,
    );
  }

  void _rememberPublished(_PathHandle handle, List<String> values) {
    handle.state.published = List<String>.of(values);
  }

  void _stage(_PathHandle handle, SettingsCommitStage stage) {
    _onStage?.call(stage);
  }

  /// `normalizeMerged` 之后逐槽核对受保护三槽：必须与最新权威**完全一致**。
  ///
  /// 重复赋同值是无害的（相等即通过），所以 A/T 的守规写法不会因此失败；但任何
  /// 试图通过这个回调改写受保护三槽（180/182/183）的实现都会在这里拿到
  /// [ArgumentError]，且发生在写盘之前——disk、prefs、live 一个字节都不会变。
  void _assertProtectedSlotsUnchanged(
    List<String> base,
    List<String> merged,
    String reason,
  ) {
    for (final slot in settingsProtectedTagSlots) {
      if (_slotAt(base, slot) == _slotAt(merged, slot)) continue;
      throw ArgumentError(
        'normalizeMerged 不得改写受保护的提示词标签槽 $slot'
        '（权威=${_slotAt(base, slot)}，回调结果=${_slotAt(merged, slot)}；'
        '本次入口：$reason）',
      );
    }
  }

  void _validatePatch(
    Map<int, String> changes, {
    required String reason,
    required bool allowProtected,
  }) {
    for (final entry in changes.entries) {
      if (entry.key < 0) {
        throw ArgumentError.value(entry.key, 'changes', '设置下标不能为负（$reason）');
      }
      if (!allowProtected && settingsProtectedTagSlots.contains(entry.key)) {
        throw ArgumentError(
          '设置槽 ${entry.key} 属于受保护的提示词标签槽，只能通过 '
          'commitPromptTagPatch 提交（本次入口：$reason）',
        );
      }
      if (allowProtected && !settingsPromptTagFamilySlots.contains(entry.key)) {
        throw ArgumentError(
          'commitPromptTagPatch 只接受标签族 $settingsPromptTagFamilySlots，'
          '收到 ${entry.key}（本次入口：$reason）',
        );
      }
    }
  }

  String _newOpId(_PathState state) =>
      '${DateTime.now().toUtc().toIso8601String()}#${state.opCounter++}';

  String _digest(List<String> values) =>
      'sha256:${sha256.convert(utf8.encode(jsonEncode(values)))}';
}

// ── 内部数据结构 ───────────────────────────────────────────────────────────

class _PathHandle {
  const _PathHandle({required this.realPath, required this.state});

  /// null 表示 App.dataPath 还没就绪：此时只写 prefs 并发布 live。
  final String? realPath;
  final _PathState state;
}

class _PathState {
  /// 队列尾。永远以"不失败"的形式续接，否则一次失败会让后续所有操作短路。
  Future<void> tail = Future<void>.value();

  /// 上次已知的权威数组，仅表示盘上状态，不代表 live 的当前值。
  List<String>? published;

  /// 上次同步观察到的 live；用于区分未变的陈旧值与本地新编辑。
  List<String>? snapshotBaseline;

  /// 已捕获但尚未被成功持久化的本地差量。
  final Map<int, String> pendingSnapshotDelta = <int, String>{};

  bool resetRequested = false;
  bool resetScheduled = false;
  bool resetting = false;

  /// callback 失败后保留错误；只允许显式 reset 重试成功后清除。
  SettingsCommitException? resetFailure;

  /// 恢复失败留下的阻断态：存在时普通提交只允许显式恢复后重新放行。
  SettingsCommitException? blocked;

  /// pending 无法读取/解码，不能证明提示词槽应取旧值还是新值。
  bool protectedSlotsUnknown = false;

  /// 普通提交回滚失败的进程内证据；只有显式恢复权威及 prefs 成功后才能丢弃。
  _OrdinaryRollback? ordinaryRollback;

  /// 恢复失败时协议上唯一有依据的三槽（prepared→旧槽 / committed→新槽）。
  Map<int, String>? provisional;

  int opCounter = 0;
}

class _OrdinaryRollback {
  _OrdinaryRollback(List<String> values, Set<int> slots)
      : values = List<String>.unmodifiable(values),
        slots = Set<int>.unmodifiable(slots);

  final List<String> values;
  final Set<int> slots;
}

class _Authority {
  const _Authority(this.values);

  final List<String> values;
}

enum _PendingPhase {
  prepared,
  committed;

  static _PendingPhase parse(Object? raw) {
    if (raw == 'committed') return _PendingPhase.committed;
    if (raw == 'prepared') return _PendingPhase.prepared;
    throw FormatException('未知的提交阶段：$raw');
  }

  String get value => name;
}

/// pending 记录：一次标签提交的全部恢复依据。
///
/// 只存**受影响的槽**（通常就是受保护三槽 180/182/183，可能含长期开关 181）的
/// 旧/新值，不存整份设置数组：其它字段的权威永远以最新盘面为准，恢复时不会顺手
/// 回滚别人。
///
/// ## 格式版本即布局版本（18 计划步骤 2.5 / M4）
///
/// * [formatVersion] = **2**：槽位键是**新布局**标签族索引 180/181/182/183；
/// * [legacyFormatVersion] = **1**：槽位键是**旧布局**标签族索引 132/136/137/180
///   （重排前的历史记录）。
///
/// 不新增 `layoutVersion` 字段是刻意的：`format` 已经完整表达了"槽位键按哪套
/// 布局解释"，再加一个字段只会让 [tryDecode] 的字段集合严格校验分裂成两套解码器。
class _PendingRecord {
  const _PendingRecord({
    required this.opId,
    required this.phase,
    required this.oldSlots,
    required this.newSlots,
    required this.digest,
    required this.createdAt,
  });

  /// 当前 journal 格式版本：槽位键为**新布局**标签族索引（180/181/182/183）。
  ///
  /// [toJson] 永远写这个版本；生产提交路径只产出 v2 记录。
  static const int formatVersion = 2;

  /// 旧布局 journal 格式版本：槽位键为**旧布局**标签族索引（132/136/137/180）。
  ///
  /// 只允许 [SettingsCommitCoordinator.upgradeJournalToNewLayout] 在显式
  /// `allowLegacyLayout: true` 时解码；普通恢复路径必须拒绝它（见 [tryDecode]）。
  static const int legacyFormatVersion = 1;

  final String opId;
  final _PendingPhase phase;
  final Map<int, String> oldSlots;
  final Map<int, String> newSlots;

  /// 当前仅随记录保存以保留格式信息；恢复证明依赖 phase 与受影响槽，不验证此摘要。
  final String digest;
  final String createdAt;

  _PendingRecord asCommitted() => _PendingRecord(
        opId: opId,
        phase: _PendingPhase.committed,
        oldSlots: oldSlots,
        newSlots: newSlots,
        digest: digest,
        createdAt: createdAt,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'format': formatVersion,
        'opId': opId,
        'phase': phase.value,
        'oldSlots': <String, String>{
          for (final entry in oldSlots.entries) '${entry.key}': entry.value,
        },
        'newSlots': <String, String>{
          for (final entry in newSlots.entries) '${entry.key}': entry.value,
        },
        'digest': digest,
        'createdAt': createdAt,
      };

  /// 解码一条 pending 记录。
  ///
  /// [allowLegacyLayout] 的语义（18 计划步骤 2.5）：
  /// * `false`（**普通恢复路径的唯一取值**）：只接受 [formatVersion]（新布局、
  ///   新家族键）。读到旧布局 `format == 1` 记录直接抛 [FormatException]。
  ///   为什么不能在这里兼容：旧家族四个编号在新布局对应完全不同的槽（旧 132/136
  ///   是 AI 槽、新 132/136 是阅读器/收藏槽），按旧索引写盘是不可逆的数据损坏；
  ///   旧记录必须先在启动早期由
  ///   [SettingsCommitCoordinator.upgradeJournalToNewLayout] 转成新布局。
  /// * `true`（**只有 journal 布局升级步骤会传**）：额外接受
  ///   [legacyFormatVersion]，此时槽位键按旧家族 [_legacyPromptTagFamilySlots]
  ///   校验，返回的记录仍是旧索引——调用方负责逐键映射后才能写回。
  ///
  /// 参数名里的 "legacy layout" 指 18 计划重排前的 185 槽布局，不是"旧备份包"。
  static _PendingRecord? tryDecode(
    Object? raw, {
    required bool allowLegacyLayout,
  }) {
    final decoded = raw is String ? jsonDecode(raw) : raw;
    if (decoded is! Map) throw const FormatException('提交记录顶层不是对象');
    final map = Map<String, dynamic>.from(decoded);
    const expectedKeys = <String>{
      'format',
      'opId',
      'phase',
      'oldSlots',
      'newSlots',
      'digest',
      'createdAt',
    };
    if (map.keys.toSet().difference(expectedKeys).isNotEmpty ||
        !map.keys.toSet().containsAll(expectedKeys)) {
      throw const FormatException('提交记录字段集合无效');
    }
    // 槽位键的合法集合完全由 format 决定：2 = 新家族、1 = 旧家族。未知 format
    // 不能猜任何一套布局，一律拒绝（上层会把它变成永久阻断并保留记录现场）。
    final format = map['format'];
    final Set<int> slotFamily;
    if (format == formatVersion) {
      slotFamily = settingsPromptTagFamilySlots;
    } else if (format == legacyFormatVersion && allowLegacyLayout) {
      slotFamily = _legacyPromptTagFamilySlots;
    } else if (format == legacyFormatVersion) {
      throw const FormatException(
        '旧布局提交记录（format=1）只能由启动时的布局升级步骤转换；'
        '恢复路径只接受新布局记录（format=2）',
      );
    } else {
      throw FormatException('不支持的提交记录版本：$format');
    }
    final opId = map['opId'];
    if (opId is! String || opId.isEmpty) {
      throw const FormatException('提交记录缺少 opId');
    }
    final phase = _PendingPhase.parse(map['phase']);
    final oldSlots = _decodeSlots(map['oldSlots'], 'oldSlots', slotFamily);
    final newSlots = _decodeSlots(map['newSlots'], 'newSlots', slotFamily);
    final oldKeys = oldSlots.keys.toSet();
    if (oldKeys.isEmpty ||
        oldKeys.length != newSlots.length ||
        !oldKeys.containsAll(newSlots.keys)) {
      throw const FormatException('oldSlots 与 newSlots 必须是相同的非空键集');
    }
    final digest = map['digest'];
    final createdAt = map['createdAt'];
    if (digest is! String || createdAt is! String || createdAt.isEmpty) {
      throw const FormatException('提交记录缺少合法 digest 或 createdAt');
    }
    // v1 返回的仍是旧索引：调用方（升级步骤）必须逐键映射后才能写回，恢复路径
    // 永远拿不到 `allowLegacyLayout: true` 的记录。
    return _PendingRecord(
      opId: opId,
      phase: phase,
      oldSlots: oldSlots,
      newSlots: newSlots,
      digest: digest,
      createdAt: createdAt,
    );
  }

  static Map<int, String> _decodeSlots(
    Object? raw,
    String field,
    Set<int> slotFamily,
  ) {
    if (raw is! Map) throw FormatException('提交记录缺少 $field');
    final slots = <int, String>{};
    raw.forEach((key, value) {
      final index = key is String ? int.tryParse(key) : null;
      if (index == null ||
          index < 0 ||
          '$index' != key ||
          !slotFamily.contains(index) ||
          value is! String) {
        throw FormatException('提交记录的 $field 含非法项：$key');
      }
      slots[index] = value;
    });
    return slots;
  }
}
