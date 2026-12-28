// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// JS 自定义源的「网络收藏」适配层：把源里的 `favorites` 能力对象包装成
// [FavoriteData]，于是网络收藏页（`pages/favorites/network_favorites_page.dart`）
// 的通用筛选 `ComicSource.sources.where((s) => s.favoriteData != null && s.isListed)`
// 会自动把这个源列出来，**主路径一行都不用改**。
//
// 「没有『全部收藏』档的源（komiic / wnacg 这类只能从站点读真实夹 id 的）首屏
// 停在收藏夹列表」也走页面的既有分支（`allFavoritesId == null`），同样不需要
// 改页面；页面只有「多夹源既没有夹列表、也没有『全部』」这一退化形态补了一个
// 防转圈的防御分支（见页面 `_loadFolders` 里 `loader == null` 的注释）。
//
// ## 为什么网络收藏页不需要改
//
// 那一页只认识 [FavoriteData] 这个契约（key / title / loadComic / loadFolders /
// addOrDelFavorite / multiFolder / allFavoritesId），从不判断来源是内置源、
// 声明式源还是 JS 源。所以「让 JS 源接入网络收藏」的正确做法是**在生产端补齐
// 契约**，而不是在消费端加分支：加分支意味着以后每加一种源都要回去改一次页面，
// 而且页面里那些随源分叉的细节（文件夹层、批量选择、封面归属）会各涨一份。
//
// ## 与 JS 运行时的关系（为什么要拆成「纯函数 + extension」）
//
// `flutter_qjs` 的原生库在 `flutter test` 里不可用（`Failed to load dynamic
// library 'flutter_qjs_plugin.dll'`），所以**所有**参数编码、返回解析、游标规则
// 都写成不碰引擎的纯函数；真正「调 JS」的那几句放在 extension [JsFavoritesRuntime]
// 里，测试用假引擎（`test/js_source_favorites_test.dart`）覆盖调用次序与实参。
//
// ## ⚠️ 续页游标为什么存在 Dart 闭包里
//
// venera 的 `favorites.loadNext(next, folder)` 里，`next` 是**源自己的不透明游标**
// （ehentai 是「下一页」链接的 URL 串），首屏传 `null`，返回值 `{comics, next}`
// 里的 `next` 要原样传回下一次。
//
// 但 `NetworkFavoriteLoader` 的签名只有 `(int page, [String? folder])`——**没有游标位**，
// 而且这个 typedef 被内置源实现着（改了要同步 6 个内置源）。两个可行做法：
//
// 1. 把 `next` 转成 Dart 值存进闭包（本实现）。实测可行，理由见 [buildJsFavoriteData]
//    的说明；
// 2. 「不存游标，翻页时从第 1 页重新拉」——ehentai 一页 25 条、上限约 30 页，
//    翻到第 10 页要串行发 10 次请求，用户看到的是越来越长的等待。
//
// 所以选 1：游标按 folder 存在闭包的 `Map` 里，`page == 1` 时清掉该 folder 的游标
// 并从 `null` 开始，`page > 1` 时把上次存的值原样传回。

import 'dart:async';

import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/storage_handlers.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';

/// 一个 JS 源的 `favorites` 能力声明（**只含静态结构，不含函数**）。
///
/// 函数本体不能读进 Dart（`flutter_qjs` 会把它们转成无法 JSON 序列化的
/// `_JSFunction`，同 `JsAccountCapability` / `JsExplorePageRecord` 的坑），
/// 所以这里只记「有没有这个方法 + multiFolder 取值」，调用时按固定路径现取现调。
class JsFavoritesDeclaration {
  const JsFavoritesDeclaration({
    this.multiFolder = false,
    this.hasLoadComics = false,
    this.hasLoadNext = false,
    this.hasLoadFolders = false,
    this.hasAddOrDelFavorite = false,
    this.hasAddFolder = false,
    this.hasDeleteFolder = false,
  });

  /// 源声明了多收藏夹（`favorites.multiFolder === true`）。
  final bool multiFolder;

  /// 单文件夹源用 `loadComics(page, folder)` 翻页。
  final bool hasLoadComics;

  /// 多文件夹源用 `loadNext(next, folder)` 翻页（游标式）。
  final bool hasLoadNext;

  final bool hasLoadFolders;
  final bool hasAddOrDelFavorite;
  final bool hasAddFolder;
  final bool hasDeleteFolder;

  /// 是否有任何能列出收藏的方法。都没声明时不该给这个源挂 [FavoriteData]
  /// ——挂上去只会得到一个「打开就报错」的标签页。
  bool get canList => hasLoadComics || hasLoadNext;

  /// 是否声明了收藏夹（只有 multiFolder 的源才需要读它）。
  bool get managesFolders => hasLoadFolders || hasAddFolder || hasDeleteFolder;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'multiFolder': multiFolder,
        if (hasLoadComics) 'loadComics': true,
        if (hasLoadNext) 'loadNext': true,
        if (hasLoadFolders) 'loadFolders': true,
        if (hasAddOrDelFavorite) 'addOrDelFavorite': true,
        if (hasAddFolder) 'addFolder': true,
        if (hasDeleteFolder) 'deleteFolder': true,
      };

  /// 从索引 JSON 解析；缺失或结构损坏返回 null（= 老索引未知）。
  static JsFavoritesDeclaration? tryParse(Object? raw) {
    if (raw is! Map) return null;
    return JsFavoritesDeclaration(
      multiFolder: raw['multiFolder'] == true,
      hasLoadComics: raw['loadComics'] == true,
      hasLoadNext: raw['loadNext'] == true,
      hasLoadFolders: raw['loadFolders'] == true,
      hasAddOrDelFavorite: raw['addOrDelFavorite'] == true,
      hasAddFolder: raw['addFolder'] == true,
      hasDeleteFolder: raw['deleteFolder'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is JsFavoritesDeclaration &&
      other.multiFolder == multiFolder &&
      other.hasLoadComics == hasLoadComics &&
      other.hasLoadNext == hasLoadNext &&
      other.hasLoadFolders == hasLoadFolders &&
      other.hasAddOrDelFavorite == hasAddOrDelFavorite &&
      other.hasAddFolder == hasAddFolder &&
      other.hasDeleteFolder == hasDeleteFolder;

  @override
  int get hashCode => Object.hash(multiFolder, hasLoadComics, hasLoadNext,
      hasLoadFolders, hasAddOrDelFavorite, hasAddFolder, hasDeleteFolder);

  @override
  String toString() => 'JsFavoritesDeclaration(multi: $multiFolder, '
      'loadComics: $hasLoadComics, loadNext: $hasLoadNext, '
      'folders: $hasLoadFolders)';
}

/// 安装期/运行期读取 `favorites` 静态结构时用的 eval name。
///
/// 公开常量：测试里的假引擎按 name 分派，改名会让「这次 eval 走的是探测还是
/// 调用」的断言立刻失败（与 [settingCallbackProbeEvalName] 同一约定）。
const String jsFavoritesProbeEvalName = '<probe favorites>';

/// 生成「读取 `favorites` 能力静态结构」的 JS 表达式。
///
/// ## 为什么只返回布尔与一个 multiFolder
///
/// 和 `explore` / `category` 的探针同一个理由：`load` / `loadNext` /
/// `addOrDelFavorite` 都是 JS 函数，整包读回来会带上 `_JSFunction`，
/// `jsonEncode` 直接抛，`saveIndex` 失败会让**整个源装不上**。
///
/// ## 为什么 `multiFolder` 要归一成严格布尔
///
/// 真实源都写成字面量 `true` / `false`，但源作者也可能写成 `"true"` 或省略。
/// venera 的口径是「省略即单文件夹」，所以这里用 `=== true` 归一，
/// 而不是把 `readPath` 拿到的任意值原样当布尔用。
String buildJsFavoritesProbeScript() => '(() => {'
    ' const source = globalThis.__jsSource;'
    ' const fav = source && source.favorites;'
    ' if (!fav || typeof fav !== "object") return null;'
    ' return {'
    '   multiFolder: fav.multiFolder === true,'
    '   loadComics: typeof fav.loadComics === "function",'
    '   loadNext: typeof fav.loadNext === "function",'
    '   loadFolders: typeof fav.loadFolders === "function",'
    '   addOrDelFavorite: typeof fav.addOrDelFavorite === "function",'
    '   addFolder: typeof fav.addFolder === "function",'
    '   deleteFolder: typeof fav.deleteFolder === "function"'
    ' };'
    ' })()';

/// 解析探针返回值；`null`/非对象返回 null（= 源没有 `favorites` 能力）。
JsFavoritesDeclaration? jsFavoritesDeclarationFromProbe(Object? raw) {
  if (raw is! Map) return null;
  return JsFavoritesDeclaration(
    multiFolder: raw['multiFolder'] == true,
    hasLoadComics: raw['loadComics'] == true,
    hasLoadNext: raw['loadNext'] == true,
    hasLoadFolders: raw['loadFolders'] == true,
    hasAddOrDelFavorite: raw['addOrDelFavorite'] == true,
    hasAddFolder: raw['addFolder'] == true,
    hasDeleteFolder: raw['deleteFolder'] == true,
  );
}

/// 老索引升级用的**静态文本解析**：从 `.js` 源码里认出 `favorites` 的能力形状。
///
/// ## 为什么需要它
///
/// `JsSourceRecord.favorites` 是后加的索引字段，用户已经装好的源在
/// `installations.json` 里没有它。注册层在启动路径上同步组装 `FavoriteData`，
/// 不能为每个源建引擎现探；而重装全部源不该是升级的唯一出路（探索页/分类目录
/// 都是靠同样的静态解析补上的）。
///
/// ## 为什么只是「正则 + 括号配对」，不是真正的 JS 解析
///
/// 只需要回答四个布尔（`multiFolder` + 有没有 `loadComics` / `loadNext` /
/// `loadFolders`），而真实源的写法高度一致：一个 `favorites = { ... }` 对象字面量
/// 里用**方法简写**（`loadComics: async (page, folder) => {}`）或**对象方法简写**
/// （`loadComics(page, folder) {}`）定义。完整 JS 词法分析要正确处理正则字面量、
/// 模板串与嵌套注释，代价远高于收益（探索页静态解析的注释里记录过同样的取舍）。
///
/// ## 返回值
///
/// - `null`：源里**完全没有** `favorites` 声明（明确没有这个能力）；
/// - 非 null：认出来的形状。**注意**：认不出 `canList` 时（对象里一个 load 方法
///   都没匹配上）返回的就是 `canList == false`，属于「看起来没有」，调用方应结合
///   能力位（`declaredCapabilities` 含 `favorites`）决定是否按乐观声明处理。
JsFavoritesDeclaration? parseFavoritesDeclarationFromSource(String sourceText) {
  final marker = RegExp(r'\bfavorites\s*=\s*\{').firstMatch(sourceText);
  if (marker == null) return null;
  final open = marker.end - 1;
  final close = _matchingBrace(sourceText, open);
  // 括号不配对（文件被截断 / 写法太怪）：整段按未知处理，交给运行期修正。
  // 用剩余全文当范围是安全的：下面只找方法名，不执行任何东西。
  final region =
      close > open ? sourceText.substring(open + 1, close) : sourceText.substring(open + 1);

  bool hasMethod(String name) {
    // 三种真实写法：
    //   loadComics: async (page, folder) => ...
    //   loadComics: function (page, folder) {...}
    //   loadComics(page, folder) {...}
    // 都要求名字后面紧跟 `:` 或 `(`，避免把注释里提到的名字当成实现。
    return RegExp('(^|[^\\w.])' '${RegExp.escape(name)}' r'\s*(:|\(|=\s*(async\s*)?(\(|function))')
        .hasMatch(region);
  }

  final multiFolder =
      RegExp(r'\bmultiFolder\s*:\s*(true|false)').firstMatch(region)?.group(1) ==
          'true';
  return JsFavoritesDeclaration(
    multiFolder: multiFolder,
    hasLoadComics: hasMethod('loadComics'),
    hasLoadNext: hasMethod('loadNext'),
    hasLoadFolders: hasMethod('loadFolders'),
    hasAddOrDelFavorite: hasMethod('addOrDelFavorite'),
    hasAddFolder: hasMethod('addFolder'),
    hasDeleteFolder: hasMethod('deleteFolder'),
  );
}

/// 从 [open]（必须是 `{`）开始找配对的 `}`；跳过字符串与注释里的括号。
///
/// 只做「跳过字符串 / 行注释 / 块注释」这一层：真实源的 `favorites` 对象里不会
/// 出现正则字面量（`js.js` 的 explore 里才有），这里保守地**不**处理正则，
/// 遇到不配对就返回 -1 由调用方退回全文（只是精度下降，不会出错）。
int _matchingBrace(String text, int open) {
  if (open < 0 || open >= text.length || text[open] != '{') return -1;
  var depth = 0;
  for (var i = open; i < text.length; i++) {
    final ch = text[i];
    if (ch == '"' || ch == "'" || ch == '`') {
      final quote = ch;
      i++;
      while (i < text.length) {
        if (text[i] == '\\') {
          i += 2;
          continue;
        }
        if (text[i] == quote) break;
        i++;
      }
      continue;
    }
    if (ch == '/' && i + 1 < text.length) {
      final next = text[i + 1];
      if (next == '/') {
        final end = text.indexOf('\n', i);
        if (end < 0) return -1;
        i = end;
        continue;
      }
      if (next == '*') {
        final end = text.indexOf('*/', i + 2);
        if (end < 0) return -1;
        i = end + 1;
        continue;
      }
    }
    if (ch == '{') depth++;
    if (ch == '}') {
      depth--;
      if (depth == 0) return i;
    }
  }
  return -1;
}

// ---------------------------------------------------------------------------
// 参数 / 返回值编解码（纯函数，测试直接断言）
// ---------------------------------------------------------------------------

/// 各源「全部收藏」那一档的 folder id——**只放能从源文本里确定的常量**。
///
/// ## 核实依据（`build/venera_pack_probe/comic_source/`，只读核对，2026-12-12）
///
/// | 源 | 声明 | 「全部」id | 出处 |
/// |---|---|---|---|
/// | `ehentai.js` | `multiFolder: true` + `loadNext` | `'-1'` | `loadFolders` L614 `folders.set("-1", "All")`、L626 `folders.set("-1", \`All (${sum})\`)`；`loadNext` L642 `if (folder !== '-1')` 才拼 `?favcat=` |
/// | `jm.js` | `multiFolder: true` + `loadComics` | `'0'` | `loadFolders` L710 `let folders = { "0": this.translate("All") }`；`loadComics` L746 `folder_id=${folder}`（`0` 是站点的「全部」伪夹） |
/// | `komiic.js` | `multiFolder: true` + `loadComics` | **无静态常量** | `loadFolders` L325-328 只把 `json.data.folders` 里的真实收藏夹塞进表；`loadComics` L350 直接把 `folder` 当 `folderId: ID!` |
/// | `wnacg.js` | `multiFolder: true` + `loadComics` | **无静态常量** | `loadFolders` L546-549 从 HTML `option` 取值并 `if (option.attributes["value"] === "") return`；`loadComics` L589 `c-${folder}` |
/// | `picacg.js` / `nhentai.js` / `copy_manga.js` | `multiFolder: false` | 不适用 | 三者的 `loadComics(page, folder)` 完全不读 `folder`（本站 `allFavoritesId` 恒为 null，整条多夹路径不进） |
///
/// ## 表里没有的源 = **没有**「全部收藏」这一档，不造一个假的
///
/// `FavoriteData.allFavoritesId` 的语义与 venera 原版一致：**null 表示这个源没有
/// 「全部收藏」**。venera 的 `_loadFavoriteData()` 从不给 JS 源设置 allFavoritesId
/// （恒为 null），网络收藏页据此跳过「All」这一档
/// （venera `network_favorites_page.dart:296/305` 都是 `if (allFavoritesId != null)`
/// 才加长度 / 才渲染 All 项），用户打开就直接看到收藏夹列表、点进某个夹才加载内容。
///
/// 本项目此前对表里没有的源兜底空串 `''`，这制造了两层错误：
/// 1. 网络收藏页把空串当成一个真实的「全部」档，在夹列表最前面插一条假条目
///    （`network_favorites_page.dart` 的 `_loadFolders` 会按 `allFavoritesId`
///    补一条「全部」）；
/// 2. 用户点它 → `loadComic(page, '')` → 源侧拼出必然 404 的地址：wnacg 是
///    `...-c-.html.html`（`loadComics` 直接模板拼接），komiic 则把空串塞进
///    GraphQL `folderId: ID!`。用户看到的是「Invalid Status Code 404」这类源侧
///    报错——这正是「网络收藏，绅士的没能加载出收藏」的来源。
///
/// 所以空串兜底**已删除**：表里没有的源返回 null，网络收藏页走「先显示收藏夹
/// 列表」的既有分支（`multiFolder && loadFolders != null` 时它本来就这么走），
/// 不需要页面改动。若源的 `loadFolders()` 真返回了名为「全部 / All」的夹，
/// 运行期认出来的 id 仍会覆盖静态表（见 [_resolvedAllFolderIds]）。
///
/// ## 为什么仍然要「表 + 运行期覆盖」两层
///
/// 硬编码只在**首屏**用得上（`FavoriteData.allFavoritesId` 是 final，组装发生在
/// 启动路径上、拿不到引擎）。源作者改了 id 就失效，所以 `loadFolders()` 成功后
/// 一律以它返回的真实表为准（见 [detectAllFavoritesFolderId] 与
/// [_rememberAllFolderId]）——表是初值，不是权威。
///
/// 两个「无静态常量」的源**故意不进表**：猜一个数字会让用户在「全部」里看到
/// 某个真实收藏夹的内容（静默的错误答案，比一次明确的报错糟得多）。它们的
/// `loadFolders` 本来就会返回真实收藏夹列表，用户点具体夹即可。
const Map<String, String> jsKnownAllFavoritesFolderIds = <String, String>{
  'ehentai': '-1',
  'jm': '0',
};

/// 首屏该用的「全部收藏」folder id：静态表命中则用它，否则 **null**
/// （= 该源没有「全部」这一档，见 [jsKnownAllFavoritesFolderIds] 的说明）。
///
/// 返回 null 而不是空串是这条链的核心：`FavoriteData.allFavoritesId` 的可空语义
/// 就是为「没有全部档」准备的（venera 的 JS 源恒为 null），网络收藏页据此不插
/// 假条目、首屏停在收藏夹列表；`loadComic` 在「全部」这一级也会明确报错而不是
/// 拿空串去请求。
String? jsInitialAllFavoritesFolderId(String jsKey) =>
    jsKnownAllFavoritesFolderIds[jsKey];

/// 把 `Favorites.loadFolders()` 的返回值解析成「id → 名称」的有序表。
///
/// 真实源返回 `{folders: {id: 名称}, favorited: [...]}`；这里只取 `folders`，
/// 并且兼容三种写法：
/// - 对象字面量 / JS `Map`（都转成 Dart Map，见 flutter_qjs 的 wrapper）；
/// - 键是数字（`{"-1": "All", 3: "收藏夹"}`）→ 统一成字符串；
/// - 名称缺失 → 用 id 当名称（否则界面只剩一排空行）。
///
/// 返回值保持源里的顺序：源通常把「全部」放在第一个，顺序会影响面板观感。
Map<String, String> jsFavoriteFoldersFromRaw(Object? raw) {
  final out = <String, String>{};
  if (raw is! Map) return out;
  final folders = raw['folders'];
  if (folders is! Map) return out;
  for (final entry in folders.entries) {
    final id = '${entry.key}';
    final name = entry.value == null ? '' : '${entry.value}'.trim();
    out[id] = name.isEmpty ? id : name;
  }
  return out;
}

/// 详情页收藏面板要的完整快照：**夹表 + 本作品已收藏在哪些夹**。
///
/// ## 为什么单独立一个类型，而不扩展 [jsFavoriteFoldersFromRaw] 的返回值
///
/// 两个消费方要的东西不同：
/// - 网络收藏页只关心 `folders`（夹表），「当前这本在不在夹里」由它自己的条目
///   列表表达；
/// - 详情页收藏面板必须**同步**知道 `isFavorite` —— 它决定底部按钮是「收藏」
///   还是「取消收藏」，也决定 `PlatformFavoritePanel._platformTarget` 的推导。
///
/// 硬把 `favorited` 塞进网络收藏页那条链路，会让它白读一个永远不用的字段；
/// 而改它的返回类型要同步改页面与一批测试。所以新增一个类型、新增一条读取入口，
/// 老入口与老类型保持原样。
class JsFavoriteFolderSnapshot {
  const JsFavoriteFolderSnapshot({
    required this.folders,
    required this.favoritedIds,
  });

  /// 夹 id → 显示名（保持源返回里的顺序）。
  final Map<String, String> folders;

  /// 本作品已收藏的夹 id；空列表 = 未收藏。
  final List<String> favoritedIds;

  /// 平台侧是否已收藏这本。**多夹源上只要在任一夹里就算已收藏**。
  bool get isFavorite => favoritedIds.isNotEmpty;

  @override
  String toString() => 'JsFavoriteFolderSnapshot(folders: ${folders.length}, '
      'favorited: $favoritedIds)';
}

/// 解析 `favorites.loadFolders(comicId)` 的**完整**返回。
///
/// ## `favorited` 的三种真实形态
///
/// venera 文档写的是「该漫画已收藏的收藏夹 id 数组」，实测源也都返回数组
/// （ehentai / jm / komiic / wnacg 的 `loadFolders` 注释一致）。但历史上也见过
/// 两种变体，为一个字段的整体形状差异就让详情页收集藏面板整块失效不值当：
/// - `List` → 每项 `'$item'`（数组形态，正常路径）；
/// - `Map` → 取 keys（个别源把「已收藏的夹」表达成 `{夹id: 名称}`）；
/// - 单个标量 → 单元素列表（单夹源的常见写法：`favorited: comic.folderId`）。
///
/// 认不出（null / 空串 / 其它类型）一律当「未收藏」，绝不猜一个夹 id ——
/// 猜错会让面板预选一个源根本没收藏的夹，用户点「取消收藏」反而失败。
JsFavoriteFolderSnapshot jsFavoriteFolderSnapshotFromRaw(Object? raw) {
  final folders = jsFavoriteFoldersFromRaw(raw);
  final favorited = <String>[];
  if (raw is Map) {
    final rawFavorited = raw['favorited'];
    if (rawFavorited is List) {
      for (final item in rawFavorited) {
        final id = item == null ? '' : '$item'.trim();
        if (id.isNotEmpty) favorited.add(id);
      }
    } else if (rawFavorited is Map) {
      for (final key in rawFavorited.keys) {
        final id = '$key'.trim();
        if (id.isNotEmpty) favorited.add(id);
      }
    } else if (rawFavorited is String) {
      final id = rawFavorited.trim();
      if (id.isNotEmpty) favorited.add(id);
    } else if (rawFavorited is num || rawFavorited is bool) {
      favorited.add('$rawFavorited');
    }
  }
  return JsFavoriteFolderSnapshot(
    folders: folders,
    favoritedIds: favorited,
  );
}

/// 单页加载结果（`{comics, maxPage?}` / `{comics, next?}` 的解析）。
class JsFavoritePage {
  const JsFavoritePage({
    required this.comics,
    this.maxPage,
    this.next,
    this.hasNextKey = false,
  });

  final List<BaseComic> comics;

  /// 源声明的总页数；null 表示「没给」（此时由上层按「本页非空即可再来一页」判断）。
  final int? maxPage;

  /// `loadNext` 模式下的下一页游标；null 表示没有下一页。
  ///
  /// ⚠️ 这是**已经转成 Dart 值**的游标（`_toDartValue`）。真实源（ehentai）返回的是
  /// URL 字符串，可以直接原样传回；极个别源可能返回对象，那种情况见
  /// [nextCursorProblem]。
  final Object? next;

  /// 返回值里到底有没有 `next` 这个键（区分「没有下一页」与「源用了别的字段名」）。
  final bool hasNextKey;

  /// 这一页游标**无法保活**的原因；null 表示这个游标可以原样传回源里。
  ///
  /// ## 为什么需要它
  ///
  /// 游标存在 Dart 闭包里，翻页时用 `callPath` 的参数编码重新拼成 JS 字面量
  /// （`engine.dart` 的 `_encodeArg`）。而 `_encodeArg` 只支持「可 JSON 化的值」——
  /// 源如果返回一个对象（比如 `{url, offset}`），它会被编码成 `{"url":...}` 这种
  /// **普通对象字面量**，已经失去了原型 / 内部状态，源再拿它做 `instanceof` 或
  /// 调方法就会失败。与其让用户在第 2 页看到一个莫名其妙的错误，不如在
  /// 第 1 页就说清楚。
  ///
  /// 字符串 / 数字 / null 是安全的（真实源全是 URL 串或页码）。
  String? get nextCursorProblem {
    final cursor = next;
    if (cursor == null || cursor is String || cursor is num) return null;
    if (cursor is bool) return null;
    return '该源的分页游标是对象（${cursor.runtimeType}），无法跨次调用原样回传';
  }
}

/// 解析 `loadComics` / `loadNext` 的返回值。
///
/// 真实源的返回形态（`build/venera_pack_probe/comic_source/` 逐个核过）：
/// - `jm.js` / `picacg.js` / `komiic.js` / `nhentai.js` / `copy_manga.js` /
///   `zaimanhua.js` / `manhuagui.js` / `ikmmh.js` 的 `loadComics`：
///   `{comics: Comic[], maxPage: number|null}`；
/// - `ehentai.js` 的 `loadNext`：`{comics: Comic[], next: string|null}`
///   （`getGalleries` 的 return）。
///
/// 容错只做「形态」不做「猜字段名」：字段名就叫 `comics` / `maxPage` / `next`，
/// 源写成别的名字就是没按契约来，猜一个字段只会让问题更难查。
JsFavoritePage jsFavoritePageFromRaw(
  Object? raw, {
  required String prefixedSourceKey,
}) {
  if (raw is! Map) {
    return const JsFavoritePage(comics: <BaseComic>[]);
  }
  final comics = <BaseComic>[];
  final items = raw['comics'];
  if (items is List) {
    for (final item in items) {
      final map = item is Map ? item : null;
      if (map == null) continue;
      try {
        comics.add(jsComicToBaseComic(map, prefixedSourceKey));
      } catch (error) {
        // 单条坏数据不能毁掉整页：与 runtime_ops 的搜索/探索同一处理。
        Log.warning('JS源', '跳过一条无法映射的收藏漫画：$error');
      }
    }
  }
  return JsFavoritePage(
    comics: comics,
    maxPage: _asPositiveInt(raw['maxPage']),
    next: _toDartValue(raw['next']),
    hasNextKey: raw.containsKey('next'),
  );
}

/// 把 JS 侧的值收敛成「能安全地再编码回 JS」的 Dart 值。
///
/// - 标量原样返回；
/// - List / Map 递归收敛（`_JSFunction` 之类的不可序列化值直接丢弃）；
/// - 其它（函数、Promise、宿主句柄）→ null，由 [JsFavoritePage.nextCursorProblem]
///   在上层给出明确原因。
Object? _toDartValue(Object? value) {
  if (value == null || value is String || value is num || value is bool) {
    return value;
  }
  if (value is List) {
    return <Object?>[for (final item in value) _toDartValue(item)];
  }
  if (value is Map) {
    final out = <String, Object?>{};
    for (final entry in value.entries) {
      final converted = _toDartValue(entry.value);
      if (converted == null && entry.value != null) continue;
      out['${entry.key}'] = converted;
    }
    return out;
  }
  return null;
}

int? _asPositiveInt(Object? value) {
  final number = value is int
      ? value
      : value is num
          ? value.toInt()
          : int.tryParse('${value ?? ''}'.trim());
  return number == null || number <= 0 ? null : number;
}

// ---------------------------------------------------------------------------
// 统一的结果归类
// ---------------------------------------------------------------------------

/// 把一次 JS 调用的结果 / 异常归类成 [Res]。
///
/// ## 为什么要看异常文案
///
/// 源的收藏方法在未登录时普遍 `throw "Login expired"`（nhentai / jm / picacg /
/// copy_manga 的注释明写「throw `Login expired` to indicate login expired」），
/// 而网络收藏页看到 `ResErrorCode.loginRequired` 才会给出「去登录」入口
/// （`networkFavoriteLoginFailure`）。JS 引擎把抛出的字符串转成 `JSError`
/// 的 message，我们只能按关键词归类——这是**尽力而为**，判不出来就归成
/// [ResErrorCode.network]（页面仍会显示原文案）。
///
/// 关键词表与探索页 `_classifyJsError` 同一口径（那里也按文案分 loginRequired /
/// accessDenied），两处不要各写一份不同的词表。
Res<T> jsFavoriteResError<T>(Object error) {
  final text = '${(error is JsSourceError) ? error.message : error}'.trim();
  final message = text.isEmpty ? '未知错误' : text;
  final lower = message.toLowerCase();
  if (lower.contains('login expired') ||
      lower.contains('login required') ||
      lower.contains('not logged') ||
      lower.contains('unauthorized') ||
      lower.contains('401') ||
      message.contains('未登录') ||
      message.contains('请先登录')) {
    return Res<T>.error(message, errorCode: ResErrorCode.loginRequired);
  }
  if (lower.contains('403') ||
      lower.contains('forbidden') ||
      lower.contains('banned') ||
      lower.contains('permission')) {
    return Res<T>.error(message, errorCode: ResErrorCode.accessDenied);
  }
  return Res<T>.error(message, errorCode: ResErrorCode.network);
}

// ---------------------------------------------------------------------------
// 运行时调用（extension：不新建生命周期类，与 runtime_ops.dart 同一约定）
// ---------------------------------------------------------------------------

/// JS 源的网络收藏调用。
extension JsFavoritesRuntime on JsSourceRuntime {
  /// 读一次 `favorites` 静态结构（运行期补探用，结果可写回索引）。
  Future<JsFavoritesDeclaration?> probeFavoritesDeclaration() async {
    try {
      final raw = host.eval(buildJsFavoritesProbeScript(),
          name: jsFavoritesProbeEvalName);
      return jsFavoritesDeclarationFromProbe(raw);
    } catch (error) {
      Log.warning('JS源', '$jsKey 读取 favorites 声明失败（按未知处理）：$error');
      return null;
    }
  }

  /// 调 `favorites.<method>(args...)`；源抛错时归一成 [Res.error]。
  ///
  /// [beginOperation] 必须在**每次用户操作**前重置宿主预算，见 runtime_ops 的说明：
  /// 不重置的话引擎建好 60 秒后第一次宿主调用就会误报「超预算」。
  Future<Res<Object?>> _callFavorites(String method, List<Object?> args) async {
    beginOperation();
    try {
      final path = 'favorites.$method';
      if (!host.hasPath('__jsSource', path)) {
        return Res<Object?>.error('该源未实现 favorites.$method',
            errorCode: ResErrorCode.unsupported);
      }
      // callPath 静态返回 Object?，但源的 async 方法给的是 Promise，
      // 用 Future.sync 解包（与 runtime_ops.dart / _jsAccountConfig 一致）。
      final raw = await Future<Object?>.sync(
          () => host.callPath('__jsSource', path, args));
      return Res<Object?>(raw);
    } catch (error, stack) {
      Log.warning('JS源', '$jsKey 的 favorites.$method 失败：$error\n$stack');
      return jsFavoriteResError<Object?>(error);
    }
  }

  /// `favorites.loadComics(page, folder)`（单文件夹源，页码式）。
  Future<Res<JsFavoritePage>> loadFavoriteComics(
    int page,
    String? folder,
  ) async {
    final res = await _callFavorites('loadComics', <Object?>[page, folder]);
    if (res.error) {
      return Res<JsFavoritePage>.error(res.errorMessageWithoutNull,
          errorCode: res.errorCode, statusCode: res.statusCode);
    }
    return Res<JsFavoritePage>(
        jsFavoritePageFromRaw(res.dataOrNull, prefixedSourceKey: prefixedSourceKey));
  }

  /// `favorites.loadNext(next, folder)`（多文件夹源，游标式）。
  ///
  /// [cursor] 必须是 [JsFavoritePage.next] 原样返回的值（首屏传 null）：
  /// ehentai 的 `next` 是「下一页」链接，传别的值（比如页码）会让站点返回 404。
  Future<Res<JsFavoritePage>> loadFavoriteNext(Object? cursor, String? folder) async {
    final res = await _callFavorites('loadNext', <Object?>[cursor, folder]);
    if (res.error) {
      return Res<JsFavoritePage>.error(res.errorMessageWithoutNull,
          errorCode: res.errorCode, statusCode: res.statusCode);
    }
    return Res<JsFavoritePage>(
        jsFavoritePageFromRaw(res.dataOrNull, prefixedSourceKey: prefixedSourceKey));
  }

  /// `favorites.loadFolders(comicId?)`；只取 `folders` 表，`favorited` 本项目暂不用。
  ///
  /// 成功 / 空表各打一条日志（2026-12-15 诊断加固）：此前只有失败才落日志，
  /// 「源返回 200 但解析出 0 个夹」与「根本没请求」在日志里长得一样。空表给
  /// WARNING，并配合 `host_network` 的 `JS网络` 行（URL / 302 / options 数）定位。
  Future<Res<Map<String, String>>> loadFavoriteFolders({String? comicId}) async {
    final res = await _callFavorites('loadFolders', <Object?>[comicId]);
    if (res.error) {
      return Res<Map<String, String>>.error(res.errorMessageWithoutNull,
          errorCode: res.errorCode, statusCode: res.statusCode);
    }
    final folders = jsFavoriteFoldersFromRaw(res.dataOrNull);
    if (folders.isEmpty) {
      Log.warning('JS源',
          '$jsKey 的 favorites.loadFolders 返回 0 个收藏夹（页面未登录、被重定向到登录页或站点结构已变）');
    } else {
      Log.info('JS源', '$jsKey 的 favorites.loadFolders 返回 ${folders.length} 个收藏夹');
    }
    return Res<Map<String, String>>(folders);
  }

  /// `favorites.loadFolders(comicId)` 的**详情页形态**：同时拿夹表与「已收藏在哪些夹」。
  ///
  /// ## 为什么和 [loadFavoriteFolders] 并存而不是改它
  ///
  /// 后者被网络收藏页按 `Res<Map<String, String>>` 消费（页面只要夹表），改返回
  /// 类型要同步改页面、假引擎测试与全部断言。而详情页收藏面板需要的是完整快照
  /// （见 [JsFavoriteFolderSnapshot]），两者消费口径不同，各自一个入口最省事。
  ///
  /// ## 传 `comicId` 的意义
  ///
  /// `loadFolders` 的入参是**可选**的：不传时源返回夹表；传了作品 id 时才额外
  /// 返回 `favorited`（这本在哪些夹）。详情页收藏面板要判断「是否已收藏」，
  /// 所以必须传 [comicId]；不传的调用方拿到的 `favoritedIds` 恒为空，
  /// 表现为「未收藏」——这正是它们该有的语义。
  Future<Res<JsFavoriteFolderSnapshot>> loadFavoriteFolderSnapshot({
    String? comicId,
  }) async {
    final res = await _callFavorites('loadFolders', <Object?>[comicId]);
    if (res.error) {
      return Res<JsFavoriteFolderSnapshot>.error(
        res.errorMessageWithoutNull,
        errorCode: res.errorCode,
        statusCode: res.statusCode,
      );
    }
    return Res<JsFavoriteFolderSnapshot>(
        jsFavoriteFolderSnapshotFromRaw(res.dataOrNull));
  }

  /// `favorites.addFolder(name)` / `favorites.deleteFolder(folderId)`。
  Future<Res<bool>> changeFavoriteFolder({
    required bool isAdding,
    required String value,
  }) async {
    final res = await _callFavorites(
        isAdding ? 'addFolder' : 'deleteFolder', <Object?>[value]);
    if (res.error) {
      return Res<bool>.error(res.errorMessageWithoutNull,
          errorCode: res.errorCode, statusCode: res.statusCode);
    }
    return const Res<bool>(true);
  }

  /// `favorites.addOrDelFavorite(comicId, folderId, isAdding, favoriteId)`。
  ///
  /// ## 实参顺序与「空值用 null 而不是空串」
  ///
  /// venera 契约是位置参数 `(comicId, folderId, isAdding, favoriteId)`，顺序错一位
  /// 源就会把 `true/false` 当 id 用（nhentai 会去请求 `/api/gallery/true/...`）。
  ///
  /// 缺失的 id **必须传 `null`**：`engine.dart` 的 `_encodeArg` 对 `null` 产出
  /// `null`，对 `''` 产出 `""`。真实源里 jm / ehentai / picacg / nhentai 都不读
  /// `favoriteId`，但 wnacg **取消收藏时只用 favoriteId**
  /// （`/users-fav_del-id-${favoriteId}.html`），传空串会拼出一个必然 404 的地址，
  /// 传 null 则至少让源自己有机会判断。
  Future<Res<bool>> addOrDelFavorite({
    required String comicId,
    required String? folderId,
    required bool isAdding,
    required String? favoriteId,
  }) async {
    final res = await _callFavorites('addOrDelFavorite', <Object?>[
      comicId,
      (folderId == null || folderId.isEmpty) ? null : folderId,
      isAdding,
      (favoriteId == null || favoriteId.isEmpty) ? null : favoriteId,
    ]);
    if (res.error) {
      return Res<bool>.error(res.errorMessageWithoutNull,
          errorCode: res.errorCode, statusCode: res.statusCode);
    }
    return const Res<bool>(true);
  }
}

// ---------------------------------------------------------------------------
// 游标队列（纯逻辑，单独可测）
// ---------------------------------------------------------------------------

/// 按 folder 维护「下一页游标」。
///
/// ## 下标约定（**务必按这个读**）
///
/// `list[i]` = 「第 `i + 1` 页请求时用的游标」，也就是「第 `i` 页**返回**的 next」。
/// 所以：
/// - 第 1 页请求：`null`（首屏，源自己给第一页）；
/// - 第 N 页请求（N ≥ 2）：`list[N - 2]`（= 第 N-1 页返回的 next）。
///
/// ⚠️ 曾写成 `list[page - 2]`，导致第 2 页拿到的是第 1 页的 next 之后又错一位，
/// 表现为「翻第 2 页直接跳到第 3 页的内容」——测试 `loadNext 的游标保活` 那一组
/// 就是为拦住这个错误写的。
///
/// ## 为什么是队列而不是 `Map<folder, cursor>`
///
/// 页码是**单调**的，而且 `NetworkFavoriteLoader` 每次只给一个 `page`。用队列存
/// 「第 1 页返回的 next」「第 2 页返回的 next」…… 之后按 `page` 取第 N 个，
/// 好处是：
/// - 请求顺序与页码顺序天然对齐（网络收藏页只做「往后追加」，不会并发翻同一列表）；
/// - 某个请求失败时，队列长度就是「已成功到第几页」，下一次重试能对上；
/// - `page == 1` 直接清空，不会把上一次会话的游标带进新的一次刷新。
///
/// ## 已知局限（如实记录，不粉饰）
///
/// 这是**会话内**的游标：页面重建（离开网络收藏页再回来）后必须从第 1 页重新开始。
/// 没有把它持久化的原因：游标是站点 URL，可能带一次性 token，存盘后过期反而
/// 让人误以为「能续上」。
class JsFavoriteCursorQueue {
  final Map<String, List<Object?>> _cursors = <String, List<Object?>>{};

  /// folder → 「这个 folder 的游标没法原样回传」的原因。
  ///
  /// 为什么需要：**首屏**如果就因为「下一页游标是对象」而整页报错，用户连第一页
  /// 都看不到——而第一页的数据完全有效。所以首屏只记下问题、照常返回数据，
  /// 等用户真去翻下一页时才把原因报出来。
  final Map<String, String> _problems = <String, String>{};

  /// 队列里「未指定 folder」这一级的内部键。
  ///
  /// 只是 Dart Map 的键，**永远不会发给源**：源侧的 folder 参数由调用方决定
  /// （页面从「全部」进列表时传 null，从具体夹进时传真实夹 id）。null 与空串
  /// 归一成同一把钥匙，保证同一个「全部」列表的翻页游标不会在两种写法下各存
  /// 一份、互相串台。
  static const String _noFolderKey = '\u0000<no-folder>';

  static String _keyOf(String? folder) =>
      (folder == null || folder.isEmpty) ? _noFolderKey : folder;

  /// 该 folder 已知「翻不动」的原因；null 表示没有。
  String? problemOf(String? folder) => _problems[_keyOf(folder)];

  /// 记下「该 folder 翻不动」；下一次 [cursorFor] 之前会被 [comicLoader] 判成错误。
  void markProblem(String? folder, String reason) {
    _problems[_keyOf(folder)] = reason;
  }

  /// 第 [page] 页该传的游标：`page <= 1` → null；否则取第 `page-1` 页返回的 next
  /// （见类注释里的下标约定）。
  Object? cursorFor(int page, String? folder) {
    if (page <= 1) return null;
    final list = _cursors[_keyOf(folder)];
    final index = page - 2;
    if (list == null || index < 0 || index >= list.length) return null;
    return list[index];
  }

  /// 第 [page] 页**是否还有已知的下一页游标**（用于判断「能不能继续翻」）。
  bool hasCursorFor(int page, String? folder) {
    final list = _cursors[_keyOf(folder)];
    return list != null && page - 2 >= 0 && page - 2 < list.length;
  }

  /// 第 [page] 页还能不能翻出内容：`false` = **已知到底**，`true` 或 `null` = 还能试。
  ///
  /// ## 三态为什么不合并成 bool
  ///
  /// - `false`：上一页明确返回了 `next: null`（venera 契约里的「没有下一页」），
  ///   这一页再去请求只会拿到重复内容或站点报错；
  /// - `null`：**没有记录**（例如页面跳过中间某页直接要第 3 页）。此时不知道到底
  ///   有没有，宁可发一次请求也不要在用户面前伪造「没有更多」；
  /// - `true`：有游标，正常请求。
  ///
  /// 实现依赖类注释里的下标约定：`list[page - 2]` = 第 `page` 页该传的游标。
  /// 队列长度不足 `page - 1` 说明还没记录到第 `page-1` 页 ⇒ 归为「未知」。
  bool? hasMorePages(int page, String? folder) {
    if (page <= 1) return null;
    final list = _cursors[_keyOf(folder)];
    if (list == null || page - 1 > list.length) return null;
    return list[page - 2] != null;
  }

  /// 记下「第 [page] 页返回的 next」；`page == 1` 时先清空该 folder。
  void record(int page, String? folder, Object? next) {
    final key = _keyOf(folder);
    if (page <= 1) {
      // 首屏重新拉取：之前的游标与「翻不动」结论都作废，重新从 null 起步。
      _cursors[key] = <Object?>[next];
      _problems.remove(key);
      return;
    }
    _problems.remove(key);
    final list = _cursors.putIfAbsent(key, () => <Object?>[]);
    // 防御：队列长度不足（前面某页失败过但用户仍然往下翻）时补齐 null，
    // 让下标与页码严格对齐，而不是静默错位到别的页的游标上。
    while (list.length < page - 1) {
      list.add(null);
    }
    if (list.length == page - 1) {
      list.add(next);
    } else {
      list[page - 1] = next;
    }
  }

  /// 清空某 folder（或全部）。
  void clear([String? folder]) {
    if (folder == null) {
      _cursors.clear();
      _problems.clear();
    } else {
      final key = _keyOf(folder);
      _cursors.remove(key);
      _problems.remove(key);
    }
  }

  /// 已成功记录到第几页（含）。
  int recordedPages(String? folder) => _cursors[_keyOf(folder)]?.length ?? 0;
}

// ---------------------------------------------------------------------------
// 组装 FavoriteData
// ---------------------------------------------------------------------------

/// 网络收藏页需要的「源侧常量」与两个外部观察点，与 JS 运行时无关。
class JsFavoriteDataSpec {
  const JsFavoriteDataSpec({
    required this.jsKey,
    required this.title,
    required this.declaration,
    this.enabled,
    this.onAllFolderIdResolved,
  });

  /// 源内部 key（`jm`，不是 `custom_js_jm`）。
  final String jsKey;

  /// 网络收藏页顶部的源标签文案（用源的显示名）。
  final String title;

  final JsFavoritesDeclaration declaration;

  /// 源在来源设置里是否启用；null 表示不在这里判断（交给注册层）。
  ///
  /// 网络收藏页的 `loadComic` 前置检查只拦 `isLoggedIn` 与 `!isEnabled`（后者读的是
  /// `ComicSource.isEnabled`），但契约层面把「停用」也交给这里判断更稳：停用的源
  /// 不应该真的去发网络请求（用户停用往往是「这个源坏了/不想用它」）。
  ///
  /// 用回调而不是布尔快照：停用是用户随时可改的设置，快照会让收藏页停留在旧状态。
  final bool Function()? enabled;

  /// 读到源自己声明的「全部收藏」folder id 时回调一次（如 ehentai 的 `-1`）。
  ///
  /// 传它而不是在组装时算：`loadFolders()` 要建引擎，而组装发生在启动路径上。
  /// 回调里只该存值，不要做别的事（它运行在收藏页的加载路径上）。本模块自己也会
  /// 记一份（见 [resetJsFavoriteState]），这个回调只是给注册层做额外观察用的。
  final void Function(String id)? onAllFolderIdResolved;
}

/// 记下「全部收藏」的 id 并通知观察者。
void _rememberAllFolderId(JsFavoriteDataSpec spec, String id) {
  _resolvedAllFolderIds[spec.jsKey] = id;
  spec.onAllFolderIdResolved?.call(id);
}

/// 从 JS 源组装 [FavoriteData]；源没声明可用的收藏加载方法时返回 null。
///
/// ## 为什么这里**不建引擎**
///
/// 本函数在 `ComicSource.refreshJsSourceRegistrations()` 里被调用，那是启动路径上的
/// 同步代码；为几十个源各建一个 JS 引擎会把启动拖垮（探索页/分类页踩过同一个坑，
/// 见 `JsExploreProvider` 文件头）。所以：
/// - **结构**怎么来：索引里的 `favorites` 声明（安装期写入；老索引运行期补探）；
/// - **函数**怎么调：`loadComic` 闭包内部才 `await JsSources.runtimeFor(jsKey)`，
///   第一次真正打开收藏页时才建那一个源的引擎。
///
/// ## 游标为什么存在闭包里（而不是字段 / 全局表）
///
/// `FavoriteData` 是 `const` 构造的不可变对象，装不下可变状态；而游标必须与
/// 「这一次会话的这次翻页」绑定。闭包是唯一自然的作用域：`FavoriteData` 被换掉
/// （源重装 / 设置变化 → 注册表重建）时游标跟着一起丢，不会出现「用旧源的游标
/// 去请求新源」。
///
/// ## 两种翻页形态的分工
///
/// | 源 | 方法 | 游标 |
/// |---|---|---|
/// | 单文件夹（jm/picacg/komiic/nhentai/copy_manga/...） | `loadComics(page, folder)` | 页码，不用存 |
/// | 多文件夹且只有 loadNext（ehentai） | `loadNext(next, folder)` | 源给的链接串，存闭包 |
///
/// 两者都声明时**优先 `loadNext`**：真实多文件夹源（ehentai）只用它，
/// 而 `loadComics` 在这些源里要么不存在，要么只是一个单文件夹实现。
FavoriteData? buildJsFavoriteData(JsFavoriteDataSpec spec) {
  final declaration = spec.declaration;
  if (!declaration.canList) return null;
  final cursors = _cursors.putIfAbsent(spec.jsKey, JsFavoriteCursorQueue.new);
  final prefixedKey = jsSourceKeyOf(spec.jsKey);
  final useCursor = declaration.hasLoadNext;

  /// `runtime()` 最近一次失败时**给用户看的原因**（成功时为 null）。
  ///
  /// 为什么用闭包外可变变量而不是改签名：`FavoriteData` 的 loader 签名是既有
  /// 契约（网络收藏页不认新参数），而每个 loader 失败时都必须带上原因。
  String? unavailableReason;

  Future<JsSourceRuntime?> runtime() async {
    final enabled = spec.enabled;
    if (enabled != null && !enabled()) {
      unavailableReason = '漫画源已停用';
      return null;
    }
    // 用统一归因而不是裸 `runtimeFor`：源的「停用 / 未安装 / 引擎跑不了它」是三种
    // 不同的真相，过去全部压成「漫画源已停用或初始化失败」——用户无法据此行动。
    final outcome = await acquireJsRuntime(spec.jsKey);
    unavailableReason = jsRuntimeUnavailableReason(outcome);
    return outcome.runtimeOrNull;
  }

  _JsFavoriteFolderState? folders;
  if (declaration.multiFolder) {
    folders = _JsFavoriteFolderState(
      // ⚠️ 源没声明 `loadFolders` 时传 null：网络收藏页在 loader 为 null 时会直接
      // 把 `allFavoritesId` 当唯一文件夹进列表。给一个「永远空表」的加载器更糟——
      // 用户会看到「暂无收藏夹」而以为源里真没收藏。
      loadFolders: declaration.hasLoadFolders
          ? () async {
              final rt = await runtime();
              if (rt == null) return _sourceUnavailable<Map<String, String>>(reason: unavailableReason);
              final res = await rt.loadFavoriteFolders();
              if (res.error) return res;
              final allId = detectAllFavoritesFolderId(res.data);
              if (allId != null) _rememberAllFolderId(spec, allId);
              return res;
            }
          : null,
      folderChanger: declaration.hasAddFolder || declaration.hasDeleteFolder
          ? (isAdding, value) async {
              final rt = await runtime();
              if (rt == null) return _sourceUnavailable<bool>(reason: unavailableReason);
              return rt.changeFavoriteFolder(isAdding: isAdding, value: value);
            }
          : null,
    );
  }

  /// 首屏的「全部收藏」folder id（静态表里的初值）；**null = 该源没有这一档**。
  ///
  /// 这里**只是初值**：`loadFolders()` 成功后 [_resolvedAllFolderIds] 里的真实
  /// id 会覆盖它（见 [allFolderId]）。表里查不到时是 null，见
  /// [jsKnownAllFavoritesFolderIds] 的说明——不再拿空串冒充。
  final String? initialAllId = jsInitialAllFavoritesFolderId(spec.jsKey);

  /// 当前「全部收藏」的 folder id：运行期读到的真实值 → 静态表初值 → null。
  ///
  /// 为什么需要运行期这一层：源作者可能改掉 id（ehentai 的 `-1` 是站点约定、
  /// jm 的 `0` 是伪夹，都可能变），`loadFolders()` 返回的表才是权威。静态表只
  /// 负责「首屏那一次请求别用错值」——那一次等不到 `loadFolders()`。
  /// 两层都没有时返回 null：**没有就是没有**，不拿空串冒充。
  String? allFolderId() {
    final resolved = _resolvedAllFolderIds[spec.jsKey] ?? folders?.allFolderId;
    if (resolved != null && resolved.isNotEmpty) return resolved;
    return initialAllId;
  }

  return FavoriteData(
    key: prefixedKey,
    title: spec.title,
    multiFolder: declaration.multiFolder,
    // 多文件夹 + 没声明 loadFolders：**不给** loadFolders。网络收藏页在没有它时
    // 会直接把 `allFavoritesId` 当唯一文件夹进列表（见 `_loadFolders` 的 loader
    // == null 分支），比给一个「永远空表」的加载器强——空表会让用户看到
    // 「暂无收藏夹」而以为源里真没收藏。若连 `allFavoritesId` 也没有（源既列不出
    // 夹、也没有「全部」档），页面会明确显示「该源未提供收藏夹列表」而不是空转。
    loadFolders: folders?.load,
    addFolder: folders?.add,
    deleteFolder: folders?.delete,
    // 「全部」这一级：静态表里查得到就用它（ehentai `-1` / jm `0`），查不到给
    // **null**（= 源没有这一档，见 [jsKnownAllFavoritesFolderIds]）。
    // `loadComic` 在真正发请求前还会再换成运行期读到的真实 id。
    allFavoritesId: declaration.multiFolder ? initialAllId : null,
    loadComic: (page, [folder]) async {
      // 多文件夹源的 folder 语义：null / 空串 = 「全部收藏」这一级（页面从夹
      // 列表点「全部」进入时传的就是它）。单文件夹源的 folder 恒为 null，源侧
      // 根本不读，直接透传。
      if (declaration.multiFolder && (folder == null || folder.isEmpty)) {
        final allId = allFolderId();
        if (allId == null) {
          // 这个源没有「全部」这一档（komiic / wnacg 只能从站点读真实夹 id）：
          // **不再**用空串去请求——那会拼出必然 404 的地址（见
          // [jsKnownAllFavoritesFolderIds] 的说明）。如实告诉调用方先去选夹，
          // 而且这一步在 `runtime()` 之前，不会建引擎、不会发网络。
          return Res<List<BaseComic>>.error(
            '${spec.title} 没有「全部收藏」，请先选择收藏夹',
            errorCode: ResErrorCode.unsupported,
          );
        }
        folder = allId;
      }
      final rt = await runtime();
      if (rt == null) return _sourceUnavailable<List<BaseComic>>(reason: unavailableReason);
      if (!useCursor) {
        final res = await rt.loadFavoriteComics(page, folder);
        if (res.error) return _forwardError(res);
        final data = res.data;
        return Res<List<BaseComic>>(data.comics, subData: data.maxPage);
      }
      // ── loadNext：首屏清空该 folder 的游标队列，翻页按页码取第 N-1 次返回的 next ──
      if (page <= 1) cursors.clear(folder);
      // 上一次返回的「下一页游标」其实没法原样传回（对象游标）：首屏当时**不该**
      // 因为「下一页翻不了」就把已经拿到的这一页丢掉，只在用户真去翻下一页时报错。
      final cursorProblem = cursors.problemOf(folder);
      if (cursorProblem != null) {
        Log.warning('JS源', '${spec.jsKey} $cursorProblem，收藏列表只能显示第一页');
        return Res<List<BaseComic>>.error('$cursorProblem，无法继续翻页',
            errorCode: ResErrorCode.unsupported);
      }
      // 已知上一页已经给过 `next: null`（= 到底了）：**不再发一次请求**。
      //
      // 为什么必须拦：ehentai 的 `loadNext(next, folder)` 写的是
      // `this.getGalleries(next ?? url, false)`——`next` 为 null 时会回落到
      // **第 1 页**的 URL。不拦的话「到底了还往下拉」会反复把第 1 页重拉回来，
      // 页面按 id 去重后一条也加不进去、`_maxPage` 也不会被更新，表现为
      // 「一直转圈但没有新内容」。
      //
      // 返回空列表就是网络收藏页认的「没有更多」信号（`res.data.isEmpty →
      // _maxPage = _page`），不需要改公共契约。
      if (cursors.hasMorePages(page, folder) == false) {
        return const Res<List<BaseComic>>(<BaseComic>[]);
      }
      final cursor = cursors.cursorFor(page, folder);
      final res = await rt.loadFavoriteNext(cursor, folder);
      if (res.error) return _forwardError(res);
      final data = res.data;
      final problem = data.nextCursorProblem;
      if (problem != null) {
        // 只记下「这个 folder 翻不动」，不丢这一页：见上面 problemOf 的说明。
        Log.warning('JS源', '${spec.jsKey} $problem，收藏列表只能显示第一页');
        cursors.markProblem(folder, problem);
      } else {
        cursors.record(page, folder, data.next);
      }
      // `NetworkFavoriteLoader` 的 `subData` 只被页面当成 `maxPage` 读
      // （`_maxPage = sub is int ? sub : int.tryParse('$sub')`），装不下「还有没有
      // 下一页」这个布尔。`loadNext` 形态的源本来也不给总页数，所以这里仍然
      // 返回 null（总数未知）；「到底了」由上面 [JsFavoriteCursorQueue.hasMorePages]
      // 的拦截 + 页面「空页即到底」的规则共同表达，不多发空请求。
      return Res<List<BaseComic>>(data.comics);
    },
    addOrDelFavorite: declaration.hasAddOrDelFavorite
        ? (comic, isAdding) async {
            // ── 多文件夹源：不猜夹，直接明确失败（与内置 komiic 同口径）──
            //
            // `NetworkFavoriteAction` 从设计之初就只有 `(comic, isAdding)`
            // （`comic_source/favorite_data.dart:7`），**没有 folder 位**。而
            // venera 的 `favorites.addOrDelFavorite(comicId, folderId, isAdding,
            // favoriteId)` 对多夹源*每次*都要 folder：
            // - ehentai 加收藏拼 `favcat=${folderId}`（L577）；
            // - jm 加收藏后要 `type=move&folder_id=${folderId}`（L695）；
            // - komiic 的 GraphQL 变量是 `folderId: ID!`（L314）；
            // - wnacg 加收藏拼 `favc_id=${folderId}`（L525）。
            // 传 null / 空串过去，站点端必然报错，用户看到的是源侧原始文案
            // （「Invalid status code: 400」这类），既看不懂也不知道该怎么办。
            //
            // 所以这里**不调 JS**，直接返回和内置 komiic
            // （`built_in/komiic.dart:136-138`）一字不差的同口径提示：
            // 多夹源的加减夹由详情页的收藏夹面板承担。
            if (declaration.multiFolder) {
              return Res<bool>.error(
                '${spec.title} 为多收藏夹源，请在详情页选择收藏夹',
                errorCode: ResErrorCode.unsupported,
              );
            }
            final rt = await runtime();
            if (rt == null) return _sourceUnavailable<bool>(reason: unavailableReason);
            return rt.addOrDelFavorite(
              comicId: comic.id,
              // 单文件夹源（`multiFolder == false`）按 venera 文档传 null
              // （「folder id, null for non-multi-folder」），并逐个核过真实源：
              // - picacg：`addOrDelFavorite(comicId, folderId, isAdding)` 只用
              //   `comicId` 打 `/comics/{id}/favourite`（picacg.js L446-459）；
              // - nhentai：只用 `comicId` 打 `/api/gallery/{id}/favorite`（L303-319）；
              // - copy_manga / hot_manga / zaimanhua / ikmmh / ccc：同样不读 folderId。
              folderId: null,
              isAdding: isAdding,
              // `favoriteId` 藏在 JS 的 `Comic` 对象里（wnacg 取消收藏依赖它），
              // 而我们的 `BaseComic`（`CustomComic`）不携带它，如实传 null。
              // 单夹源的 `favoriteId` 都只是形参、从不使用；依赖它的 wnacg 是
              // 多夹源，在上面的分支就已经被拦掉了。
              favoriteId: null,
            );
          }
        : null,
  );
}

/// 多文件夹源的收藏夹状态：`loadFolders()` 之外还记住「全部收藏」的 id。
///
/// 为什么要记：`FavoriteData.allFavoritesId` 是 final，而「全部」的 id 有两个来源：
///
/// 1. **静态表**（[jsKnownAllFavoritesFolderIds]）：ehentai `-1`、jm `0` 这类写死
///    在源里的常量，首屏就能用上；
/// 2. **运行期**（这里）：`loadFolders()` 返回的真实表。它才是权威——源作者可能
///    改 id，只有它能纠正。
///
/// 静态表覆盖不了「源更新后 id 变了」，所以 `loadFolders()` 成功后一律用它纠正，
/// 同一次会话里「从某个收藏夹返回全部」以及第 2 页起的翻页请求都用纠正后的值。
/// 若源根本没有「全部」这一档（komiic / wnacg），认不出来时这里保持 null，
/// 上层据此明确报错而不是拿空串去请求。
class _JsFavoriteFolderState {
  _JsFavoriteFolderState({this.loadFolders, this.folderChanger});

  /// 真正调源 `favorites.loadFolders` 的加载器；null = 源没声明该方法
  /// （此时收藏页会退化到「只有一个『全部』」的列表；连「全部」也没有时页面会
  /// 显示「该源未提供收藏夹列表」）。
  final Future<Res<Map<String, String>>> Function()? loadFolders;

  /// `add` = true 是新建、false 是删除；源两个都没实现时为空（不给入口）。
  final Future<Res<bool>> Function(bool isAdding, String value)? folderChanger;

  /// 源自己声明的「全部收藏」folder id；null = 还没读到，或源没有这一档。
  String? allFolderId;

  /// 收藏页要的加载器；源没声明时返回 null（**不给**一个永远空表的假加载器）。
  Future<Res<Map<String, String>>> Function()? get load => loadFolders == null
      ? null
      : () async {
          final res = await loadFolders!();
          if (res.error) return res;
          final detected = detectAllFavoritesFolderId(res.data);
          if (detected != null) allFolderId = detected;
          return res;
        };

  Future<Res<bool>> add(String name) async =>
      await (folderChanger?.call(true, name) ??
          Future<Res<bool>>.value(const Res<bool>.error('该源不支持新建收藏夹',
              errorCode: ResErrorCode.unsupported)));

  Future<Res<bool>> delete(String folder) async =>
      await (folderChanger?.call(false, folder) ??
          Future<Res<bool>>.value(const Res<bool>.error('该源不支持删除收藏夹',
              errorCode: ResErrorCode.unsupported)));
}

/// 源未就绪/已停用时统一的错误。
///
/// [reason] 来自 `runtime()` 的归因（停用 / 未安装 / 引擎初始化失败…），把病因
/// 如实带到网络收藏页；不传时退回旧口径，供老调用点兼容。
Res<A> _sourceUnavailable<A>({String? reason}) => Res<A>.error(
      reason == null || reason.isEmpty ? '漫画源已停用或初始化失败' : reason,
      errorCode: ResErrorCode.unsupported,
    );

/// 把子调用的错误按原 [ResErrorCode] / [statusCode] 转发出去。
///
/// ⚠️ 必须用 `Res.error` 而不是 `Res.fromErrorRes`：后者把 `_data` 写成 null 的同时
/// 会丢掉泛型里的 subData，而且它接收的是 `Res<T>`（同一泛型），这里跨泛型转发
/// 用显式构造最直白。
Res<A> _forwardError<B, A>(Res<B> res) => Res<A>.error(
      res.errorMessageWithoutNull,
      errorCode: res.errorCode,
      statusCode: res.statusCode,
    );

/// 从 `loadFolders()` 的结果里认出「全部收藏」的 id。
///
/// 真实源没有统一的契约标明哪个是「全部」，只能按两条经验判据：
/// 1. 名称里含「全部 / All」（ehentai: `All (123)`、jm: `全部`）；
/// 2. 认不出来时返回 null —— **不猜**。猜错会让用户在「全部」里看到某一个
///    收藏夹的内容，比多一次请求更糟（猜错是静默的错误答案）。
String? detectAllFavoritesFolderId(Map<String, String> folders) {
  for (final entry in folders.entries) {
    final name = entry.value.trim();
    if (name.startsWith('全部') ||
        name.startsWith('All') ||
        name.startsWith('all') ||
        name.toUpperCase() == 'ALL') {
      return entry.key;
    }
  }
  return null;
}

/// 每个源一份游标队列（按 jsKey）。
///
/// ## 为什么放在文件级而不是闭包里
///
/// 注册表重建（`refreshJsSourceRegistrations`）会重新组装 `FavoriteData`；队列如果
/// 跟着组装走，一次无关的「装/卸别的源」就会让当前收藏页的翻页回到第一页。
/// 按 jsKey 常驻则「源没变，游标就还在」，而源被卸载时由
/// [resetJsFavoriteCursors] 清掉，不会把旧游标带进重装后的新源。
final Map<String, JsFavoriteCursorQueue> _cursors = <String, JsFavoriteCursorQueue>{};

/// 丢掉某个源（或全部源）的翻页游标；源卸载/重装时调用。
void resetJsFavoriteCursors([String? jsKey]) {
  if (jsKey == null) {
    _cursors.clear();
  } else {
    _cursors.remove(jsKey);
  }
}

/// 多文件夹源里「全部收藏」的 folder id —— **运行期读到的真实值**（按 jsKey）。
///
/// 与静态表 [jsKnownAllFavoritesFolderIds] 的分工：
/// - 静态表 = 首屏初值（`FavoriteData.allFavoritesId` 是 final，组装发生在启动
///   路径上、拿不到引擎，只能先用写死的常量）；
/// - 本表 = `loadFolders()` 返回的真实表里认出来的 id，**优先级高于静态表**。
///   源作者改了 id 时只有这里能纠正；源本来就没有「全部」这一档（komiic /
///   wnacg）时这里始终为空，`allFolderId()` 保持 null（**不拿空串冒充**）。
///
/// 记在源级别而不是 `FavoriteData` 里：`FavoriteData.allFavoritesId` 是 final，
/// 读到真实值时它早已交给收藏页了；记在这里后，同一次会话里第二次打开该源的
/// 网络收藏（或从某个收藏夹返回「全部」）就能用上真实 id。
final Map<String, String> _resolvedAllFolderIds = <String, String>{};

/// 处理 JS 源网络收藏相关代码时统一的全量清理入口（源卸载 / 测试）。
void resetJsFavoriteState([String? jsKey]) {
  resetJsFavoriteCursors(jsKey);
  if (jsKey == null) {
    _resolvedAllFolderIds.clear();
  } else {
    _resolvedAllFolderIds.remove(jsKey);
  }
}