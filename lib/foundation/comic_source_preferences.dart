import 'package:crypto/crypto.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/network/res.dart';

/// One persistence path for source preferences and legacy consumers.
///
/// 06 S1：物理写入改由共享的 [SettingsCommitCoordinator] 负责——与
/// `Appdata.updateSettings`、`setSearchMode`、设置导入同一条按 settings 文件路径
/// 串行的队列，只提交本次变化的槽并与最新 disk 权威合并。
///
/// 这里**不再**自建串行队列、**不再**在失败时整份回滚旧快照：那会在并发时把
/// 别人刚提交成功的字段一起写回旧值（典型症状：改一个来源开关，标签列表自己
/// 退回上一个版本）。失败时协调器只撤本补丁涉及的槽，并抛
/// [SettingsCommitException]。
///
/// 来源/Explore 通知仍留在本类：协调器只负责持久化，不 import 任何网络或 UI
/// 模块；因此**标签提交不会误触**这里的 `notifyAvailabilityChanged`。
class ComicSourcePreferences {
  static Future<void> save(Map<int, String> changes, {String? sourceKey}) =>
      _save(changes, sourceKey: sourceKey);

  static Future<void> _save(Map<int, String> changes,
      {String? sourceKey}) async {
    // 171 是来源配置的派生槽：必须基于**合并后的权威数组**重新编码，否则补丁
    // 里旧的来源开关会与本机新加的源条目脱节（协调器允许在合并后做纯值归一化）。
    final report = await appdata.settingsCommit.commitPatchWithReport(
      changes,
      reason: 'comicSourcePreferences',
      normalizeMerged: (merged) =>
          ComicSourceSettings.fromSettings(merged).writeTo(merged),
    );
    final oldConfig = ComicSourceSettings.fromSettings(report.base);
    final newConfig = ComicSourceSettings.fromSettings(report.merged);
    final enabledChanged = sourceKey != null &&
        oldConfig.isEnabled(sourceKey) != newConfig.isEnabled(sourceKey);
    final contentChanged =
        changes.keys.any(const {20, 29, 75, 17, 85, 86, 89}.contains);
    ComicSource.notifyAvailabilityChanged(
        sourceKey, enabledChanged || contentChanged);
    if (sourceKey == 'ehentai' ||
        changes.keys.any(const {20, 47, 75}.contains)) {
      EhNetwork().clearResponseCache();
    }
    ExploreBindings.instance?.refreshContext();
    App.notifyDisplaySettingsChanged();
    await ComicSourceCheckIn.instance.synchronize(sourceKey: sourceKey);
  }

  static Future<void> saveConfig(ComicSourceSettings config,
          {String? sourceKey}) =>
      save({comicSourceSettingsIndex: config.encode()}, sourceKey: sourceKey);

  static Future<void> setEnabled(ComicSource source, bool enabled) async {
    final config = ComicSourceSettings.fromSettings(appdata.settings);
    config.enabled[source.key] = enabled;
    await saveConfig(config, sourceKey: source.key);
    if (!enabled) OnlineDownloadManager.instance.pauseSource(source.key);
  }

  static Future<void> saveSourceData(
      ComicSource source, String key, String value,
      {bool notify = true}) async {
    final existed = source.data.containsKey(key);
    final previous = source.data[key];
    source.data[key] = value;
    try {
      await source.saveData();
    } catch (_) {
      if (existed) {
        source.data[key] = previous;
      } else {
        source.data.remove(key);
      }
      rethrow;
    }
    if (notify) ComicSource.notifyAvailabilityChanged(source.key);
    ExploreBindings.instance?.refreshContext();
  }

  static Future<void> clearCookieFamily(
      ComicSource source, CookieJarSql jar, String host,
      {required Future<void> Function() logout}) async {
    final data = Map<String, dynamic>.from(source.data);
    final cookies = jar.snapshotDomainAndSubdomains(host);
    try {
      await logout();
      jar.deleteDomainAndSubdomains(host);
    } catch (_) {
      source.data
        ..clear()
        ..addAll(data);
      jar.restoreDomainAndSubdomains(host, cookies);
      try {
        await source.saveData();
      } catch (_) {}
      rethrow;
    }
    ComicSource.notifyAvailabilityChanged(source.key);
  }
}

class ComicSourceCheckIn {
  ComicSourceCheckIn._();
  static final instance = ComicSourceCheckIn._();
  static const channel = MethodChannel('picakeep/comic_source_check_in');
  final Map<String, Future<Res<bool>>> _pending = {};
  final ValueNotifier<Map<String, String>> statuses = ValueNotifier({});

  /// Inject a neutral fake request in tests. Production checks live login state.
  Future<Res<bool>> Function(ComicSource)? requestOverride;
  @visibleForTesting
  Future<void> Function(ComicSource)? freshStateReaderOverride;
  @visibleForTesting
  static Future<void> Function()? afterFreshStateSourceReadOverride;
  DateTime Function() clock = DateTime.now;

  @visibleForTesting
  static Future<void> readFreshStateForTesting(ComicSource source) =>
      _readFreshState(source);

  String get platformDescription => Platform.isAndroid
      ? 'Android：每天尝试，需网络；系统省电可能延期（原生接入待设备验收）'
      : Platform.isIOS
          ? 'iOS：当前工程没有后台宿主，仅可手动签到'
          : '桌面：启动时检查，每个账号每天至多一次成功签到';

  Future<void> synchronize({String? sourceKey}) async {
    final config = ComicSourceSettings.fromSettings(appdata.settings);
    for (final key in ['picacg', 'jm']
        .where((key) => sourceKey == null || sourceKey == key)) {
      final source = ComicSource.find(key);
      // R18 隐藏源等同停用其后台签到：关闭时 Android 分支走 `cancel`
      // 取消已排程，桌面/前台也不再主动发起签到请求。
      final enabled = config.isSourceListed(key) &&
          config.automaticCheckIn[key] == true &&
          source != null &&
          source.isEnabled &&
          source.isLoggedIn;
      if (Platform.isAndroid) {
        try {
          await channel.invokeMethod<void>(
              enabled ? 'schedule' : 'cancel', {'sourceKey': key});
        } on MissingPluginException {
          statuses.value = {...statuses.value, key: 'Android调度宿主不可用，请手动签到'};
        } on PlatformException catch (error) {
          statuses.value = {...statuses.value, key: '后台注册失败：${error.message}'};
        }
      } else if (enabled && !Platform.isIOS) {
        unawaited(run(key).then<void>((_) {},
            onError: (Object error, StackTrace stack) {
          statuses.value = {...statuses.value, key: '签到失败：$error'};
        }));
      }
    }
  }

  Future<Res<bool>> run(String key,
      {bool manual = false, bool recheckPersistedState = false}) {
    final existing = _pending[key];
    if (existing != null) return existing;
    final future =
        _run(key, manual: manual, recheckPersistedState: recheckPersistedState);
    _pending[key] = future;
    unawaited(future
        .whenComplete(() => _pending.remove(key))
        .then<void>((_) {}, onError: (_, __) {}));
    return future;
  }

  Future<Res<bool>> _run(String key,
      {required bool manual, required bool recheckPersistedState}) async {
    final source = ComicSource.find(key);
    if (source == null) {
      return const Res.error('请启用并登录该源后签到');
    }
    // 手动/后台入口的双重防御：隐藏源不得被旧路由、深链或后台排程绕过。
    if (!source.isListed) {
      return const Res.error('该来源已隐藏');
    }
    // Use a separate state file and an OS lock. A headless worker must never
    // rewrite its stale credential snapshot after a foreground logout, and two
    // engines must not submit the same account/day concurrently.
    final stateFile = File('${App.dataPath}/check_in_state/$key.json');
    await stateFile.parent.create(recursive: true);
    final lock =
        await File('${stateFile.path}.lock').open(mode: FileMode.append);
    await lock.lock(FileLock.exclusive);
    try {
      if (recheckPersistedState) {
        try {
          await (freshStateReaderOverride ?? _readFreshState)(source);
        } catch (_) {
          return const Res.error('无法确认最新账号与设置，未提交签到');
        }
      }
      if (!source.isEnabled || !source.isLoggedIn) {
        return const Res.error('源或账号状态已变化');
      }
      if (!manual &&
          ComicSourceSettings.fromSettings(appdata.settings)
                  .automaticCheckIn[key] !=
              true) {
        return const Res.error('自动签到未开启');
      }
      final user = source.data['user'];
      final accountValue = source.data['uid'] ??
          (user is Map ? user['id'] : null) ??
          source.data['account']?.toString() ??
          source.data['token'].toString();
      final account = sha256.convert(utf8.encode('$accountValue')).toString();
      final now = clock();
      final stamp = '${now.year}-${now.month}-${now.day}|$account';
      Map<String, dynamic> state = {};
      if (await stateFile.exists()) {
        try {
          state = Map<String, dynamic>.from(
              jsonDecode(await stateFile.readAsString()) as Map);
        } catch (_) {}
      }
      if (!manual && state['success'] == stamp) {
        return const Res(true, subData: '今日已签到');
      }
      if (!source.isEnabled || !source.isLoggedIn) {
        return const Res.error('源或账号状态已变化');
      }
      final result = requestOverride != null
          ? await requestOverride!(source)
          : key == 'picacg'
              ? await PicacgNetwork().punchIn()
              : await JmNetwork()
                  .dailyChk(source.data['uid']?.toString() ?? '');
      final message = result.success
          ? result.subData?.toString() ?? '签到成功'
          : result.errorMessageWithoutNull;
      statuses.value = {...statuses.value, key: message};
      state['lastResult'] = message;
      if (result.success && result.data == true) state['success'] = stamp;
      await stateFile.writeAsString(jsonEncode(state), flush: true);
      return result;
    } finally {
      await lock.unlock();
      await lock.close();
    }
  }

  /// The worker must not use the snapshot read before waiting for its file lock.
  static Future<void> _readFreshState(ComicSource source) async {
    final data = jsonDecode(await File(source.filePath).readAsString());
    await ComicSourceCheckIn.afterFreshStateSourceReadOverride?.call();
    final settings = await appdata.settingsCommit.readAuthoritativeSettings();
    if (settings.length <= comicSourceSettingsIndex ||
        data is! Map ||
        data.keys.any((key) => key is! String)) {
      throw const FormatException('签到快照无效');
    }

    // Capture after the last await. Preserve actual local edits, while the fresh
    // authority replaces stale values that were unchanged in the live list.
    final localDelta = appdata.settingsCommit.captureSnapshotDelta();
    final rebased = List<String>.of(settings);
    localDelta.forEach((slot, value) {
      while (rebased.length <= slot) {
        rebased.add('');
      }
      rebased[slot] = value;
    });
    appdata.settings = rebased;
    appdata.settingsCommit.rebaseAuthoritativeSnapshot(
      settings,
      preserveLocalDelta: localDelta,
    );
    source.data
      ..clear()
      ..addAll(Map<String, dynamic>.from(data));
  }
}

/// Android JobService launches only this task; it never initializes downloads,
/// Explore, WebViews, or the application UI.
@pragma('vm:entry-point')
Future<void> comicSourceCheckInBackground() async {
  WidgetsFlutterBinding.ensureInitialized();
  const channel = ComicSourceCheckIn.channel;
  var success = false;
  try {
    final key = await channel.invokeMethod<String>('ready');
    if (key != null) {
      await App.init();
      await appdata.readEssentialData();
      SingleInstanceCookieJar(
          '${App.dataPath}${Platform.pathSeparator}cookies.db');
      await ComicSource.init();
      success = (await ComicSourceCheckIn.instance
              .run(key, recheckPersistedState: true))
          .success;
    }
  } finally {
    await channel.invokeMethod<void>('done', {'success': success});
  }
}
