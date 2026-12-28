// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// 存储类宿主方法的实现：load_setting / load_data / save_data / delete_data / isLogged。
//
// 为什么这些必须是**同步**返回：真实源大量同步使用，例如
//   let domain = this.loadSetting('apiDomain')   // 不能是 Promise
// 所以数据放在内存缓存里同步读，写操作改缓存后异步落盘。
//
// ## `load_setting` 找不到声明时为什么要带「具体是哪一种缺」
//
// 旧实现只抛 `Setting not found: <key>`，于是归因层（`load_outcome.dart`）只能
// 把**所有**缺声明的情形都说成「请重新安装该源」。可其中有一种重新安装根本治
// 不好：安装期把空的声明表写进了索引（见 `sources.dart` 的
// `collectDeclaredSettings` 说明）。那句提示会把用户困在「重装 → 还是报错 →
// 再重装」的死循环里，而且日志里也看不出是哪一种。
//
// 现在按三种真相分别抛错（措辞仍是 `Setting not found`，保留归因层的分类）：
//
//   - `Setting not found: <key>`：索引里有这个源的声明，但这份声明里没有该键
//     → 同一 key 下装了另一个源 / 声明被替换，重装同一份源有意义；
//   - `Setting not found: <key> (源没有登记任何设置声明…)`：索引里声明整份是
//     空的 → 坏的安装记录，需要重装；
//   - `Setting not found: <key> (声明里没有读到 type…)`：声明存在但解析不出
//     `type`，安装期没能写全，同样需要重装。
//
// 后两种还有一种可能：索引是老版本写坏的。为了**不逼用户重装**，这里会在两条
// 自愈路径上顺手修好——见 [JsDeclaredSettingsRecovery]。

import 'dart:async';

import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/source_setting_declaration.dart';

/// 一个源在内存里的 `.data` 内容（等价于 `<key>.data` 的 JSON）。
typedef JsSourceData = Map<String, dynamic>;

/// 源声明的设置项：{ 键: { title, type, default, ... } }。
typedef JsDeclaredSettings = Map<String, Map<String, dynamic>>;

/// 「从源文件重新读出设置声明」的接缝（同步实现）。
///
/// 为什么要有它：老版本安装的源可能带着**空的/残缺的设置声明**进了索引
/// （`sources.dart` 的 `collectDeclaredSettings` 文件头有完整成因）。修复之后
/// 重装当然能写好索引，但让用户为一条我们自己的安装缺陷去手动重装所有源并不
/// 合理——拿到引擎时源文件就在手边，顺带把声明读回来即可。
///
/// 返回 null 表示「这次读不出可信声明」（源文件丢了 / 解析失败），调用方保持原样。
/// 实现方（`JsSources`）负责判重与落盘，本文件只管调用时机。
typedef JsDeclaredSettingsRecovery = JsDeclaredSettings? Function(String jsKey);

/// 判断一份声明是否残缺：空表、或某项解析不出 type。
///
/// 与 `sources.dart` 的安装期判定**必须同口径**，否则「安装时说好、运行期说坏」
/// 会来回抖动。两处都落到同一个 [parseSourceSettings] 上，不各写一份。
bool isDeclaredSettingsIncomplete(JsDeclaredSettings declared) {
  if (declared.isEmpty) return true;
  return parseSourceSettings(declared).length != declared.length;
}

/// 处理存储类宿主方法。
///
/// [dataOf] 取某个源的内存数据（不存在时返回空 Map）。
/// [declaredSettingsOf] 取某个源声明的设置默认值。
/// [persist] 把某个源的完整 `.data` 落盘（调用方实现，本文件不碰文件系统）。
/// [recoverDeclaredSettings] 声明残缺时的自愈接缝（见 [JsDeclaredSettingsRecovery]）；
/// 不传表示不自愈（安装期的临时引擎走这条，那时还没有可信的 jsKey）。
///
/// 返回普通值 —— flutter_qjs 会同步交给 JS，源可以直接用。
Object? handleStorageMessage(
  Map<dynamic, dynamic> message, {
  required JsSourceData Function(String jsKey) dataOf,
  required JsDeclaredSettings Function(String jsKey) declaredSettingsOf,
  required void Function(String jsKey, JsSourceData data) persist,
  JsDeclaredSettingsRecovery? recoverDeclaredSettings,
}) {
  final method = message['method'];
  final key = message['key'];
  if (method is! String || key is! String) {
    throw ArgumentError('存储方法需要 method 与 key');
  }

  switch (method) {
    case 'load_data':
      final dataKey = message['dataKey'];
      if (dataKey is! String) throw ArgumentError('load_data 缺少 dataKey');
      // 与 venera 语义一致：没存过就是 null（不是抛错）。
      return dataOf(key)[dataKey];

    case 'save_data':
      final dataKey = message['dataKey'];
      if (dataKey is! String) throw ArgumentError('save_data 缺少 dataKey');
      final data = dataOf(key);
      data[dataKey] = message['data'];
      persist(key, data);
      return null;

    case 'delete_data':
      final dataKey = message['dataKey'];
      if (dataKey is! String) throw ArgumentError('delete_data 缺少 dataKey');
      final data = dataOf(key);
      data.remove(dataKey);
      persist(key, data);
      return null;

    case 'load_setting':
      final settingKey = message['settingKey'];
      if (settingKey is! String) throw ArgumentError('load_setting 缺少 settingKey');
      // 三级回退，顺序不能变（与 venera js_engine.dart:165-170 一致）：
      //   ① 用户保存过的值 → ② 源声明的生效值（default / 第一个选项 / 类型兜底）
      //   → ③ 抛错
      final settings = dataOf(key)['settings'];
      if (settings is Map) {
        final saved = settings[settingKey];
        if (saved != null) return saved;
      }
      // ② 交给设置面板的同一个解析器算「没存过时的生效值」。
      //
      // 为什么不再只认 `default`：真实源大量省略 `default`（picacg.js 的
      // imageQuality 只有 options，jm.js 的 refreshDomains 是 callback），
      // venera 的前端面板对这类项按「第一个选项 / false / ''」显示；若这里仍
      // 抛错，用户在面板上看到「低」、源执行时却崩在 loadSetting 上。两处口径
      // 必须一致，所以共用 `resolveSourceSettingValue`（见其文件头注释）。
      final declaredSettings = declaredSettingsOf(key);
      final result = resolveDeclaredSettingOnce(declaredSettings, settingKey);
      // `is Object` 而不是 `!= null`：设置项的值本身可以是 null（例如 select 没
      // 选中任何选项、源声明 `default: null`），那种情况必须原样返回给源，不能
      // 被当成「没解析出来」再抛错。
      if (result is Object) return result;
      // ③ 声明残缺（空表 / 缺 type）：先试着从磁盘上的源文件把声明读回来。
      //
      // 为什么在**这里**自愈而不是让用户重装：load_setting 永远发生在源自己的
      // 代码里，此刻引擎就在跑，调用方能同步读源文件。老索引里的空声明是我们
      // 早期版本的安装缺陷留下的，用户没有任何办法自己判断，只会按提示反复重装。
      // 自愈成功就直接按正常路径返回，用户无感；失败才抛出带真相的错误。
      final recovery = recoverDeclaredSettings;
      if (recovery != null && isDeclaredSettingsIncomplete(declaredSettings)) {
        final repaired = recovery(key);
        if (repaired != null && !isDeclaredSettingsIncomplete(repaired)) {
          final recovered = resolveDeclaredSettingOnce(repaired, settingKey);
          // `is Object` 同理：自愈读到的生效值本身可能就是 null。
          if (recovered is Object) return recovered;
          // 自愈拿到的是一份真声明，但里面确实没有这个键：那问题就不在安装
          // 记录上（源与索引对不上），走下面的「源没声明这一项」分支说明真相。
          throw StateError(
              'Setting not found: $settingKey（已从源文件恢复 ${repaired.length} 项声明，'
              '但其中没有这一项）');
        }
      }
      throw _settingNotFound(settingKey, declaredSettings);

    case 'isLogged':
      // P0 简化：有 account 数据即视为已登录；真实登录态由 P1 接管。
      final account = dataOf(key)['account'];
      return account != null;

    default:
      throw UnsupportedError('未实现的存储方法：$method');
  }
}

/// 在给定声明表里解析出某个设置项的生效值；解析不出返回 null。
///
/// 为什么抽成公开函数：`load_setting` 与自愈后重试必须**走同一条判定**，
/// 否则「自愈成功但解析口径不同」会变成更难查的第二种症状。
Object? resolveDeclaredSettingOnce(
  JsDeclaredSettings declaredSettings,
  String settingKey,
) {
  final declared = declaredSettings[settingKey];
  if (declared == null) return null;
  final declaration = parseSourceSettings({settingKey: declared}).firstOrNull;
  if (declaration == null) return null;
  // switch 永远算得出 bool、input 永远算得出 String、select 有选项也算得出，
  // 但 select 既无 default 又无选项时返回 null——那属于「声明没写全」，必须
  // 继续抛错让归因层处理，不能假装成功返回 null（源会把它当「没设置」用）。
  return resolveSourceSettingValue(declaration, null);
}

/// 按三种真相构造 `Setting not found` 错误。
///
/// 三种都保留 `Setting not found` 前缀：归因层（`load_outcome.dart` 的
/// `looksLikeStaleSettingDeclaration`）靠它把这类失败归成「设置声明与安装记录
/// 不一致」并给出「重新安装」的出路；括号里补的是给**排查**看的真相。
StateError _settingNotFound(String settingKey, JsDeclaredSettings declared) {
  final declaredItem = declared[settingKey];
  if (declaredItem != null) {
    // 声明在，但（a）没有可用的 type，或（b）type 既无 default 也无可用选项。
    // 两种都是「这一项对 loadSetting 等于不存在」，都属于安装期没写全/源写坏了。
    return StateError('Setting not found: $settingKey'
        '（这项声明无法算出生效值，原始声明=$declaredItem）');
  }
  if (declared.isEmpty) {
    // 索引里整份声明为空：安装期写坏的老记录，重装（或本函数自愈）可修复。
    return StateError('Setting not found: $settingKey'
        '（安装记录里这个源没有任何设置声明，疑似安装期没读全）');
  }
  // 有其它声明、就是没有这一项：同一 key 下换了源 / 源版本与索引对不上。
  return StateError('Setting not found: $settingKey'
      '（安装记录里有 ${declared.length} 项声明但没有这一项：'
      '${declared.keys.join(",")}）');
}

/// JS 源的 `ComicSource.key` 统一前缀。
///
/// 必须是 `custom_` 开头：`base_comic_codec.dart:27` 的 kind 分发只认内置源 +
/// `declarative` + `custom_` 前缀，其它一律抛 ArgumentError；
/// `download_model.dart:1079` 也只对 `custom_` 映射收藏类型。
String jsSourceKeyOf(String jsKey) => 'custom_js_$jsKey';

/// 写操作的异步落盘辅助：吞掉异常只记日志，不打断源。
///
/// 源不该因为磁盘写失败而整个搜索失败，所以这里不向上抛。
void persistSafely(Future<void> Function() write) {
  unawaited(write().catchError((Object error) {
    Log.warning('JS源存储', '落盘失败：$error');
  }));
}