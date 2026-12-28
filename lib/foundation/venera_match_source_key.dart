// venera 匹配的 sourceKey 归一（89 §14.4.2 / §14.13 R1、R13）。
//
// 同一个源在三个地方有不同形态，匹配执行前必须先归一：
// - 导入基线（`VeneraMark.sourceKey` / `VeneraCoveredItem.sourceKey`）：内置源
//   小写（`jm`）或 venera 旧口径 `custom_<key>`；图片收藏反查不到时甚至是原始串；
// - 统一详情入口（`fetchOnlineComicDetail`）：只认内置 6 源小写与 JS 源
//   `custom_js_<key>`（保留大小写）；
// - 下载记录 `json.sourceKey`：写回旧口径（内置小写 / `custom_<key>`，见
//   `veneraDownloadSourceKeyForDetailSource`）——那是写回器的事，本文件只做
//   「能不能归一成统一详情可接受的 sourceKey」。
//
// 本文件不碰网络、不读库；只做字符串归一与源注册表查询。

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart'
    show isJsSourceKey, jsSourceRecordFor;
import 'package:picakeep/comic_source/js_source/storage_handlers.dart'
    show jsSourceKeyOf;

/// 统一详情入口支持的内置 6 源（小写）——与 `online_detail_info.dart` 的分派集合一致。
const Set<String> veneraMatchBuiltInDetailSourceKeys = <String>{
  'picacg',
  'jm',
  'ehentai',
  'nhentai',
  'komiic',
  'pixiv',
};

/// 默认的「该 JS 源是否已安装」判定：索引里有记录或注册表里有该源。
bool defaultVeneraJsSourceInstalled(String prefixedSourceKey) {
  return jsSourceRecordFor(prefixedSourceKey) != null ||
      ComicSource.find(prefixedSourceKey) != null;
}

/// 把导入基线的 sourceKey 归一成统一详情入口可用的 sourceKey。
///
/// 规则（89 §14.4.2）：
/// 1. 内置 6 源（大小写不敏感）→ 小写常量；
/// 2. `custom_js_<key>` → 原样（trim 后保留 jsKey 大小写），要求已安装；
/// 3. `custom_<key>`（venera 旧口径）→ 拼 `custom_js_<key>`，若已安装则用它；
///    未装时若 key 以 `_2` 结尾（类型哈希碰撞回退形态 `custom_<key>_2`）→ 剥掉
///    `_2` 再试一次；仍未装 → null；
/// 4. 其它（未知串、声明式源等）→ null（调用方按 `unsupportedSource` 处理，
///    页面给「手动指定」出路）。
///
/// [jsSourceInstalled] 可注入测试；默认查源注册表（不建引擎）。
String? resolveVeneraDetailSourceKey(
  String? baselineSourceKey, {
  bool Function(String prefixedSourceKey)? jsSourceInstalled,
}) {
  final trimmed = baselineSourceKey?.trim() ?? '';
  if (trimmed.isEmpty) return null;

  final lower = trimmed.toLowerCase();
  if (veneraMatchBuiltInDetailSourceKeys.contains(lower)) return lower;

  final installed = jsSourceInstalled ?? defaultVeneraJsSourceInstalled;

  if (isJsSourceKey(trimmed)) {
    return installed(trimmed) ? trimmed : null;
  }

  const customPrefix = 'custom_';
  if (!trimmed.startsWith(customPrefix)) return null;
  final rawKey = trimmed.substring(customPrefix.length);
  if (rawKey.isEmpty) return null;

  // 先试原串：`custom_<key>` → `custom_js_<key>`。
  final direct = jsSourceKeyOf(rawKey);
  if (installed(direct)) return direct;

  // 碰撞回退形态 `custom_<key>_2`：剥掉末尾 `_2` 再试一次（只剥一次）。
  if (rawKey.endsWith('_2') && rawKey.length > 2) {
    final strippedKey = rawKey.substring(0, rawKey.length - 2);
    final stripped = jsSourceKeyOf(strippedKey);
    if (installed(stripped)) return stripped;
  }
  return null;
}

/// 默认的「该源已启用」判定（统一详情入口前置拦截，交接待办 154 / 122 §12.4 偏差 6）。
///
/// 统一入口本身不看启用开关；停用源不该因为「匹配」而继续发请求。
/// 找不到源（未注册 / 未装）同样按不可用处理。
bool defaultVeneraMatchSourceEnabled(String detailSourceKey) {
  final source = ComicSource.find(detailSourceKey);
  return source != null && source.isEnabled;
}
