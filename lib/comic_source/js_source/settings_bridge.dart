// JS 源「声明式设置」的读写接缝。
//
// 设置面板只认这一个接口（`SourceSettingsHost`），本文件负责把它落到
// `js_sources/<key>.data` 的 `settings` 键上，并且**保持每个源各自的写入通道**。
//
// ## 为什么不能"顺手用 ComicSource.data 写"
//
// JS 源有两份互不相干的存储：
//   - `ComicSource.data`（`<dataPath>/comic_source/custom_js_<key>.data`）：本仓
//     自己用的，`token` / `name` / `account` 等键在这里；
//   - `JsSources` 的 `.data`（`<dataPath>/js_sources/<key>.data`）：**源自己**通过
//     `loadData` / `loadSetting` 读的那份，`settings` 键必须落这里，否则用户在
//     面板上改完，源执行时读到的还是旧值（而且是静默的，没有任何报错）。
//
// ## 为什么优先经引擎的 `saveData`
//
// 源的实例数据在 JS 侧是权威副本。如果只改 Dart 缓存的 `settings` 键而不告诉
// 引擎，源在此之后调用 `saveData()`（它会把自己实例上的整份 `.data` 写回磁盘）
// 就会**用旧快照覆盖掉用户刚改的值**。所以引擎已建时走 JS 侧的
// `this.data['settings'][k]=v; this.saveData()`；引擎未建时没有这个风险
// （建引擎时会从磁盘重新读），直接改缓存 + 落盘即可，也不必为一个设置面板
// 把整个 JS 引擎建起来。
//
// `saveData()` 在 venera 的 JS API 里是同步的（`comic_source_page.dart:941` 就是
// `source.saveData();` 不 await），所以这里同步调用、`Future.sync` 解包即可。

import 'dart:async';
import 'dart:convert';

import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/source_settings_host.dart';
import 'package:picakeep/network/res.dart';

import 'lookup.dart';
import 'dispatch.dart';
import 'load_outcome.dart';
import 'sources.dart';
import 'storage_handlers.dart';
import 'store.dart';

/// 实例上保存用户设置的键（与 venera `source.data['settings']` 同名）。
const String _settingsDataKey = 'settings';

/// 运行期执行「设置项对应的 JS 函数」时用的 eval name。
///
/// 公开常量：测试用假引擎按 name 分派（`test/source_setting_callback_test.dart`），
/// 改名会让「这次 eval 走的是调用还是探测」的断言立刻失败。安装期探测用的是
/// `settingCallbackProbeEvalName`（`sources.dart`），两者不能混用。
const String settingCallbackCallEvalName = '<call setting callback>';

/// callback 设置项的执行上限。
///
/// 取 30 秒：`HostBudget` 的单操作预算是 60 秒，这里必须**先**超时，才能给用户
/// 一个「超时」的可读原因，而不是落到「宿主调用超预算」这种内部说法。
const Duration kSettingCallbackTimeout = Duration(seconds: 30);

/// 把 `ComicSource.key`（`custom_js_<key>`）绑定到该 JS 源的设置存储。
///
/// 返回 null 表示这个 key 不是 JS 源 —— **调用方据此回退到声明式源**，不要
/// 在这里猜：`custom_` 前缀同时被声明式源使用，凭前缀判断会串源。
SourceSettingsHost? jsSourceSettingsHost(String prefixedSourceKey) {
  final jsKey = jsKeyOfSourceKey(prefixedSourceKey);
  if (jsKey == null) return null;
  return JsSourceSettingsHost(jsKey);
}

class JsSourceSettingsHost extends SourceSettingsHost {
  JsSourceSettingsHost(this.jsKey) : super(sourceLabel: jsSourceKeyOf(jsKey));

  /// 源内部 key（如 `jm`，不含 `custom_js_` 前缀）。
  final String jsKey;

  JsSourceRecord? get _record => JsSources.index[jsKey];

  @override
  Map<String, Map<String, dynamic>> get declaredSettings =>
      _record?.declaredSettings ?? const {};

  @override
  Map<String, dynamic> get savedSettings {
    final settings = JsSources.dataOf(jsKey)[_settingsDataKey];
    if (settings is Map) {
      return <String, dynamic>{
        for (final entry in settings.entries) '${entry.key}': entry.value,
      };
    }
    // `.data` 里没有 settings 键（源从没存过设置）：返回空表，所有设置项
    // 走声明里的默认值（[SourceSettingsHost.valueOf] 的回退链）。
    return const <String, dynamic>{};
  }

  @override
  Future<void> writeSetting(String key, Object? value) async {
    final runtime = JsSources.runtimes[jsKey];
    if (runtime != null) {
      final written = _writeThroughEngine(runtime, key, value);
      if (written) return;
      // 引擎写入失败（源没有 data 对象 / 源里的 saveData 抛错）才落到下面：
      // 宁可退一步用宿主的直写，也不让用户的修改静默丢失。
    }
    await _writeThroughStore(key, value);
  }

  /// 执行源声明的 callback 设置项（走与 `invokeSettingCallback` 同一条通道）。
  @override
  Future<Res<bool>> invokeCallback(String settingKey) =>
      invokeSettingCallback(jsKey, settingKey);

  /// 经源的实例写：`this.data['settings'][k] = v; this.saveData()`。
  ///
  /// 返回 false 表示引擎这条路走不通（已记日志），调用方走直写兜底。
  bool _writeThroughEngine(JsSourceRuntime runtime, String key, Object? value) {
    try {
      budgetFor(jsKey).reset();
      // 实例数据不一定是"普通对象"：源可能把 data 做成 getter 或者根本没声明。
      // 用一段带防御的 JS 而不是裸取值，避免 TypeError 打穿到 UI。
      final probe = runtime.host.eval(
        '(() => { const s = globalThis.__jsSource;'
        ' if (!s || typeof s !== "object") return "noInstance";'
        ' if (typeof s.saveData !== "function") return "noSaveData";'
        ' if (!s.data || typeof s.data !== "object") return "noData";'
        ' return "ok"; })()',
        name: '<probe saveData>',
      );
      if (probe != 'ok') {
        Log.warning('源设置', '$jsKey 的实例不支持 saveData（$probe），改用宿主直写');
        return false;
      }
      final payload = _jsLiteral(key);
      final encoded = _jsLiteralValue(value);
      runtime.host.eval(
        'globalThis.__jsSource.data["$_settingsDataKey"] ='
        ' globalThis.__jsSource.data["$_settingsDataKey"] || {};'
        ' globalThis.__jsSource.data["$_settingsDataKey"][$payload] = $encoded;'
        ' globalThis.__jsSource.saveData();',
        name: '<saveSetting>',
      );
      // 宿主侧的同一份内存缓存也要改：`loadSetting` 读的是它（storage_handlers
      // 的 `dataOf`），不改就会出现「源自己的实例里是新值、宿主回给源的还是
      // 旧值」——两条读路径打架比任何一条都不对更难查。
      _applyToCache(key, value);
      return true;
    } catch (error) {
      Log.warning('源设置', '$jsKey 经引擎写入设置 $key 失败，改用宿主直写：$error');
      return false;
    }
  }

  /// 宿主直写：改内存缓存里的 `settings` 键，再整份落盘。
  ///
  /// 先把旧值记下来，落盘失败时回滚——缓存与磁盘不一致会让下一次 `save_data`
  /// 把用户根本没保存成功的值写出去。
  Future<void> _writeThroughStore(String key, Object? value) async {
    final data = JsSources.dataOf(jsKey);
    final previousSettings = data[_settingsDataKey];
    _applyToCache(key, value);
    final store = JsSources.store;
    if (store == null) {
      Log.warning('源设置', 'JS 源存储未初始化，设置 $key 只改了内存');
      return;
    }
    try {
      await store.writeDataValue(jsKey, _settingsDataKey, data[_settingsDataKey]);
    } catch (error) {
      _restoreCache(previousSettings);
      Log.error('源设置', '$jsKey 保存设置 $key 失败：$error');
      rethrow;
    }
  }

  /// 把一项设置写进宿主侧缓存（`JsSources.dataOf` 返回的那份 Map）。
  ///
  /// 值为 null 表示删除该键，让源回到声明里的默认值（与 venera 里"没存过"
  /// 的状态一致）——而不是存一个 null，那会让 `loadSetting` 的 ① 分支命中
  /// 一个 null 值。
  void _applyToCache(String key, Object? value) {
    final data = JsSources.dataOf(jsKey);
    final current = data[_settingsDataKey];
    final next = <String, dynamic>{
      if (current is Map)
        for (final entry in current.entries) '${entry.key}': entry.value,
    };
    if (value == null) {
      next.remove(key);
    } else {
      next[key] = value;
    }
    data[_settingsDataKey] = next;
  }

  void _restoreCache(Object? settings) {
    final data = JsSources.dataOf(jsKey);
    if (settings == null) {
      data.remove(_settingsDataKey);
    } else {
      data[_settingsDataKey] = settings;
    }
  }

  /// 是否已经能拿到「非空」的设置存储（`.data` 或索引）。
  ///
  /// 面板据此提示「源未装载」：JS 源列表为空时，用户不该以为"这个源没有设置项"。
  bool get isAvailable => _record != null;

  /// 「为什么没有设置项」的**准确**说明；可用时返回 null。
  ///
  /// ## 为什么不能再统一说「安装信息还没装载完成，请重启应用」
  ///
  /// 这句话只在「启动装载还没跑完」时成立。可现实里 `_record == null` 更常见的原因是
  /// **索引里真的没有这个源**（用户在别处删了它、导入失败留下空壳、或索引写盘失败），
  /// 那种情况重启一百次也不会好——让用户去重启是把他引到死路上。
  /// 这里按 [JsSources.isLoaded] 把两种真相分开：没跑完 → 等/重启；跑完了但没记录 →
  /// 重新安装该源。
  String? get unavailableDescription {
    if (isAvailable) return null;
    if (!JsSources.isLoaded) {
      return 'JS 源列表还没装载完成（应用启动未完成，或本次装载失败），请重启应用后再试';
    }
    return '安装索引里没有这个源（可能已被删除或导入未完成），请重新安装该源';
  }
}

/// 执行源声明的 `callback` 设置项（venera 的"按钮 + 源函数"）。
///
/// 流程：取运行时 → 重置宿主预算 → 运行期再探一次「有没有函数」→ 现取现调
/// `settings[key].callback()` → 等 Promise 完成 / 超时。
///
/// ## 为什么调用前还要再探一次
///
/// 索引里的 `hasCallback` 是**安装那一刻**的快照；源文件被手工替换、源实例结构
/// 变化后它会过期。这里用运行中的实例现探一次，明确 false 时给出「没有可执行的
/// 函数」而不是让 JS 抛 `TypeError`（后者的文案对用户没有意义）。**探测抛错
/// （不知道）时仍然尝试调用**——不把「不知道」当「没有」，否则老源与
/// `get settings()` getter 形态的源（`wnacg.js`）会被永远拒绝。
///
/// ## 超时的诚实边界
///
/// JS 跑在 UI isolate，Dart 侧没有中断手段。`Future.timeout` 只是**放弃等待**，
/// 源函数可能仍在引擎里跑。所以文案只说「超时 / 已停止等待」，**绝不写
/// 「已终止」**——声称终止是撒谎。同步死循环型 callback 连超时都拦不住
/// （会阻塞到引擎自身的 20s timeout），这是已知边界，不在文案里承诺。
Future<Res<bool>> invokeSettingCallback(
  String jsKey,
  String settingKey, {
  Duration timeout = kSettingCallbackTimeout,
}) async {
  if (settingKey.isEmpty) {
    return const Res.error('设置键不能为空，无法执行源函数');
  }
  // 已建引擎的源直接复用（`acquireJsRuntime` 内部第一步就是这个判断）；否则由它
  // 建引擎并执行源文件。取不到时**如实说原因与出路**，不要假装「源没有这个功能」，
  // 也不要只说「还没装载完成」——对一个根本没装、或写法超出引擎能力的源，
  // 那句话是错的（且"重试"永远好不了）。
  final outcome = await acquireJsRuntime(jsKey);
  final runtime = outcome.runtimeOrNull;
  if (runtime == null) {
    final reason = jsRuntimeUnavailableReason(outcome) ?? 'JS 源引擎没能初始化';
    final remedy = outcome is JsRuntimeUnavailable
        ? outcome.remedy
        : (outcome is JsRuntimeBuildFailed
            ? buildFailureRemedy(outcome)
            : '请稍后重试');
    // 文案里不再写「未安装或初始化失败」这种把两种真相糊在一起的说法：原因与
    // 出路都由归因层给出，用户能据此判断该重装还是该重启。
    return Res.error('该源的 JS 引擎取不到，暂时无法执行回调：$reason。$remedy');
  }
  // 每次用户操作前重置预算：HostBudget 的 60s 计时从首次 tick 起算，不重置的话
  // 引擎建好 60 秒后第一次宿主调用就会误报「超预算」。
  budgetFor(jsKey).reset();
  try {
    if (JsSources.probeSettingCallback(runtime.host, settingKey) == false) {
      return Res.error(
          '源没有可执行的函数：设置项「$settingKey」的 callback 不存在；'
          '若这是旧版本安装的源，重新安装该源即可');
    }
    final literal = jsStringKeyLiteral(settingKey);
    // 用字符串下标取键（理由同 probes：键可能带点号 / 引号，点号路径会拼坏）。
    // 明确不存在时抛一个带标记的错误，避免「探测失败 → 调用时没找到 → 误报成功」。
    final call = runtime.host.eval(
      '(() => {'
      ' const settings = globalThis.__jsSource && globalThis.__jsSource.settings;'
      ' const item = settings ? settings[$literal] : undefined;'
      ' if (!item || typeof item.callback !== "function")'
      '   throw new Error("<picakeep:no-callback>");'
      ' return item.callback();'
      ' })()',
      name: settingCallbackCallEvalName,
    );
    // 同步源函数直接返回普通值；async 源函数返回 Promise → flutter_qjs 转成
    // Dart Future，`Future.value` 会把它展平成「等这次调用完成」。
    await Future<Object?>.value(call).timeout(timeout);
    return const Res(true);
  } on TimeoutException {
    return Res.error(
        '执行设置项「$settingKey」超时（${_describeDuration(timeout)}），已停止等待；'
        '源函数可能仍在 JS 引擎中运行，宿主无法中断它');
  } catch (error) {
    if ('$error'.contains('<picakeep:no-callback>')) {
      return Res.error('源没有可执行的函数：设置项「$settingKey」的 callback 不存在');
    }
    return Res.error('执行源函数失败：$error');
  }
}

/// 超时文案里的时长（30 秒 / 30 毫秒）；避免 `inSeconds` 把 30ms 说成「0 秒」。
String _describeDuration(Duration value) =>
    value.inSeconds >= 1 ? '${value.inSeconds} 秒' : '${value.inMilliseconds} 毫秒';

/// 把字符串转成 JS 单引号字面量（设置键来自不可信的外部源文件）。
///
/// 设置键会拼进一段 eval 的源码里，直接拼接等于让源文件可以在宿主里执行任意
/// 代码。转义顺序不能反：先转反斜杠，再转引号、换行等。
String _jsLiteral(String value) {
  final buffer = StringBuffer("'");
  for (final unit in value.codeUnits) {
    switch (unit) {
      case 0x5C: // \
        buffer.write(r'\\');
      case 0x27: // '
        buffer.write(r"\'");
      case 0x0A: // 换行
        buffer.write(r'\n');
      case 0x0D: // 回车
        buffer.write(r'\r');
      case 0x2028: // JS 里也是换行的行分隔符
        buffer.write(r'\u2028');
      case 0x2029:
        buffer.write(r'\u2029');
      default:
        buffer.writeCharCode(unit);
    }
  }
  buffer.write("'");
  return buffer.toString();
}

/// 把 Dart 值转成 JS 字面量。
///
/// 设置面板只会写入 String / bool / num / null（select 落选项原始值，switch 落
/// bool，input 落字符串）。其它形态一律退化成 JSON 文本再由 JS 侧 `JSON.parse`，
/// 保证可执行且不注入——但面板当前不会产生这种值，属于兜底。
String _jsLiteralValue(Object? value) => switch (value) {
      null => 'null',
      bool b => b ? 'true' : 'false',
      num n when n.isFinite => '$n',
      String s => _jsLiteral(s),
      _ => 'JSON.parse(${_jsLiteral(_jsonEncodeValue(value))})',
    };

String _jsonEncodeValue(Object? value) {
  try {
    return const JsonEncoder().convert(value);
  } catch (_) {
    return 'null';
  }
}
