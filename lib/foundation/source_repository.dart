// venera 源仓库（`index.json`）的读取、解析与批量版本比对。
//
// ## 这一层为什么单独存在
//
// 「源仓库列表」与「检查更新」共用**同一份**协议解析与**同一套**版本语义：
//
//   1. 仓库首页是一个 JSON 数组，每项描述一个源（见 [SourceRepoEntry]）；
//   2. 「检查更新」就是拿这份数组里的 `key → version` 与本地安装索引比对。
//
// 两处各写一遍必然会漂移——最典型的是下载地址拼接：venera 的规则（见
// [resolveRepoSourceUrl]）对 `.../` 与 `.../index.json` 两种仓库地址给出**不同**
// 结果，抄错一处就会出现「列表里能装、检查更新装到 404」。所以解析与拼接都放在
// 这里，UI 层只负责渲染。
//
// ## 关于协议的可信度
//
// 本仓未联网确认过真实 `index.json` 的内容，字段名按 venera
// `_ComicSourceListState` 的读法反推：`key` / `name` / `version` / `fileName` /
// `url` / `description`。**因此每个字段都做防御性解析**：缺 `key` 的条目整条
// 丢弃（没有 key 无法判断是否已安装，装了也会被当成新源重复安装）；其余字段
// 缺失时退化成「空串」或「用 key/name 兜底显示」，绝不让一条坏数据打断整份列表
// 或让整次检查更新失败。
//
// ## 落盘
//
// 仓库地址存 **settings 231 槽**（`kSourceRepositoryUrlSettingIndex`）：按用户
// 2026-12-11 的要求「对应区域用完了就增加槽位」走了 R12 布局变更——231 → 232、
// 版本章 `'2'` → `'3'`、扩展段「操作队列通知」扩成「操作队列通知与源仓库」
// 231..231（1 活 0 预留）。为什么不复用 221（漫画源派生 JSON 槽）：221 每次保存都
// 用 `ComicSourceSettings` 数据模型整份重编码，不在模型里的字段会被**静默清掉**
// （224「不再提示」的注释记录过同一个坑）。
library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/app_dio.dart';

/// 源开发文档地址（「帮助」按钮打开它）。
///
/// 本仓没有自己的源开发文档，而用户写的源就是 venera 的 JS 格式——指向 venera
/// 的官方 JS API 文档，才是对「怎么写一个源」真正有用的地方。
const String kSourceRepositoryHelpUrl =
    'https://github.com/venera-app/venera/blob/master/doc/js_api.md';

/// venera 官方源仓库地址（与 venera `appdata.dart:370` 的 `_defaultSourceListUrl`
/// **逐字一致**）。
///
/// 用 `@main` 的 jsDelivr 引用而不是 raw：venera 自己就是这个名字，用户拿两边的
/// 仓库地址对比时应当看到同一个字符串。
const String kDefaultSourceListUrl =
    'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/index.json';

/// 仓库地址在 settings 里的槽位（232，扩展段「操作队列通知与源仓库」）。
///
/// 登记方式见 `docs/架构/settings.md`「源仓库地址槽（231）」与 057 登记表：
/// 231 = 版本槽 226 之后、原扩展段 227..230 的下一位；占用它要求版本章从 `'2'`
/// 升到 `'3'`（布局变更），`lib/base.dart` 的默认数组同步补到 232 项。
///
/// ⚠️ 本常量必须与 `settings_layout_map.dart` 的 `kSettingsSlotCount` 对齐：
/// `test/settings_layout_map_test.dart` 会断言 `kSettingsSlotCount == 232` 且
/// 本槽落在扩展段内，改一处漏一处会被测试拦下。
const int kSourceRepositoryUrlSettingIndex = 231;

/// 已保存的仓库地址。
///
/// 读 `appdata.settings[231]`：空串 = 从未改过，回落官方地址；脏值（手改 / 旧版本
/// 写坏）同样回落——它会被拼进 Dio 请求，`file://` 之类的协议会让「刷新仓库」变成
/// 读本地文件。越界（正常不会发生）也回落默认地址，不让页面因此报错。
String readSourceListUrl() {
  try {
    const index = kSourceRepositoryUrlSettingIndex;
    if (index >= appdata.settings.length) return kDefaultSourceListUrl;
    return normaliseSourceListUrl(appdata.settings[index]);
  } catch (error) {
    Log.warning('源仓库', '读取仓库地址失败，用默认地址：$error');
    return kDefaultSourceListUrl;
  }
}

/// 保存仓库地址到 settings 231 槽。
///
/// 经 `settingsCommit` 提交（与其它设置同一条串行写盘链路）；写失败抛错交给调用方
/// ——但调用方（仓库页关闭时）把失败降级成一条日志：地址只是「下次打开时的默认值」，
/// 写不进去不该把一次正常的浏览变成「保存失败」弹窗。
Future<void> saveSourceListUrl(String url) async {
  final normalised = normaliseSourceListUrl(url);
  if (appdata.settings[kSourceRepositoryUrlSettingIndex] == normalised) return;
  // 先改内存再落盘：内存值立刻生效（同一帧内重新打开仓库页看到的就是新地址），
  // 落盘走协调器，失败只回滚内存。
  final previous = appdata.settings[kSourceRepositoryUrlSettingIndex];
  appdata.settings[kSourceRepositoryUrlSettingIndex] = normalised;
  try {
    await appdata.updateSettings();
  } catch (error) {
    appdata.settings[kSourceRepositoryUrlSettingIndex] = previous;
    rethrow;
  }
}

/// 仓库地址的当前值：剥空白 → 必须是 http(s)，否则回落默认地址。
///
/// 为什么脏值必须回落而不是原样返回：这个值会被拼进 Dio 请求，`file://` 之类的
/// 协议会让「刷新仓库」变成读本地文件；而空串会让下载地址拼接退化成一个残缺的
/// 相对路径。
String normaliseSourceListUrl(String? raw) {
  final text = (raw ?? '').trim();
  return isHttpUrl(text) ? text : kDefaultSourceListUrl;
}

/// 是否是可直接请求的 http(s) 地址。
///
/// 与 `components/source_actions.dart` 的 `isHttpUrl` 判据相同，但**不跨层复用**：
/// 那边在 `components/`（UI 层），本文件在 `foundation/`，foundation 反过来依赖
/// components 会把分层搞反。判据本身是六行纯函数，重复的代价小于层次污染。
bool isHttpUrl(String value) {
  final uri = Uri.tryParse(value.trim());
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

/// 仓库里的一个源条目。
///
/// 字段全部按「可能缺失」处理：真实仓库里 `description` / `url` 都可能是缺省
/// 的（`url` 缺省时按 [resolveRepoSourceUrl] 用目录 + `fileName` 拼出来）。
class SourceRepoEntry {
  const SourceRepoEntry({
    required this.key,
    required this.name,
    required this.version,
    required this.fileName,
    this.description,
    this.url,
  });

  /// 源 key（与安装索引 `JsSources.index` 的 key 同一语义，用来判断「装没装」）。
  final String key;

  /// 显示名。
  final String name;

  /// 仓库声明的版本号（与安装了的那份的 `JsSourceRecord.version` 比较）。
  final String version;

  /// `.js` 文件名（拼下载地址用）。
  final String fileName;

  /// 附加说明（列表里拼在版本号后面）。
  final String? description;

  /// 完整下载地址；缺省时由 [downloadUrl] 按仓库地址拼出。
  final String? url;

  /// 列表里显示的标题：名字为空时退回 key（空标题的条目用户无法辨认）。
  String get displayName => name.trim().isEmpty ? key : name.trim();

  /// 下载这个源的 `.js` 的地址。
  Uri? downloadUrl(String listUrl) {
    final explicit = (url ?? '').trim();
    if (isHttpUrl(explicit)) return Uri.tryParse(explicit);
    final relative = fileName.trim();
    if (relative.isEmpty) return null;
    return Uri.tryParse(resolveRepoSourceUrl(listUrl, relative));
  }

  /// 从仓库 JSON 的一项解析；**没有 key 的条目返回 null**（见文件头）。///
  /// 版本号缺省时退化成空串而不是 `0.0.0`：空串在版本比较里是「最低」，
  /// 会让本地已装版本被判成「不需要更新」——这比伪装成 `0.0.0` 更保守，
  /// 也更容易在日志里看出「这份仓库没写版本号」。
  static SourceRepoEntry? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final key = _text(raw['key']);
    if (key.isEmpty) return null;
    // venera 用 `fileName`；个别二手仓库写成 `file` / `path`，一并认。
    final fileName =
        _text(raw['fileName']).isNotEmpty ? _text(raw['fileName']) : _text(raw['file']);
    final url = _text(raw['url']);
    final description = _text(raw['description']);
    return SourceRepoEntry(
      key: key,
      name: _text(raw['name']),
      version: _text(raw['version']),
      fileName: fileName.isNotEmpty ? fileName : _text(raw['path']),
      url: url.isEmpty ? null : url,
      description: description.isEmpty ? null : description,
    );
  }

  @override
  String toString() => 'SourceRepoEntry($key, v$version)';
}

/// 把任意 JSON 值转成去首尾空白的字符串；`null` / 对象 / 数组都给空串。
///
/// 为什么不直接 `'$value'`：仓库是外部数据，`version: 1.2`（JSON 数字）这种写法
/// 真实存在，`toString()` 能得到 `1.2`；但对象/数组拼出来的文字没有意义，宁可当
/// 缺失处理。
String _text(Object? value) {
  if (value == null) return '';
  if (value is String) return value.trim();
  if (value is num || value is bool) return '$value';
  return '';
}

/// 按 venera 的规则拼出「仓库地址目录 + 文件名」。
///
/// ## 规则（与 venera `comic_source_page.dart:482-495` 逐字一致）
///
/// ```dart
/// if (listUrl 去掉协议头后 contains '/'))
///   url = listUrl.substring(0, listUrl.lastIndexOf('/') + 1) + fileName;
/// else
///   url = '$listUrl/$fileName';
/// ```
///
/// 也就是「**最后一个斜杠**之前的部分 + 文件名」：仓库地址的**末段一律视为文件名**
/// （无论它叫 `index.json` 还是 `repo`），这是 venera 的语义，本仓照抄。
///
/// - `https://cdn.jsdelivr.net/gh/a/b@main/index.json`
///   → `https://cdn.jsdelivr.net/gh/a/b@main/` + `x.js`；
/// - `https://example.com/repo/index.json` → `https://example.com/repo/x.js`；
/// - `https://example.com/repo/`（末尾带斜杠 = 明确的目录）
///   → 直接追加，仍是 `repo/x.js`，不会出现 `repo//x.js`；
/// - `https://example.com/repo`（末尾不带斜杠）→ 末段被当文件名，
///   得到 `https://example.com/x.js`。**这是有意保留的 venera 语义**：
///   想让 `repo` 当目录就得写末尾斜杠的地址（或 `repo/index.json`）。
///
/// 另外两个边界（venera 没处理、但用户手填一定会遇到）：
/// - `https://example.com`（只有主机名）→ 剥头后没有斜杠，补 `/文件名`，
///   否则会把 `https://` 里的斜杠当目录、或者更糟：直接拼成 `example.comx.js`；
/// - `listUrl` 为空 → 只有文件名；裸域名（`cdn.jsdelivr.net`）→ 同样补 `/`。
///
/// **离线仓库**：`listUrl` 是 `file://` 或没有协议头时，上面两条规则仍给出一个
/// 形态正确的相对路径——本仓的网络层只发 http(s)，所以这类地址在下载时会被
/// 拒绝并如实提示，不会误读本地文件。
String resolveRepoSourceUrl(String listUrl, String fileName) {
  final name = fileName.trim();
  final base = listUrl.trim();
  if (base.isEmpty) return name;
  if (name.isEmpty) return base;

  // 末尾已经是斜杠：它本身就是目录边界，直接追加（不会出现 `repo//a.js`）。
  if (base.endsWith('/')) return '$base$name';

  // 剥掉开头的协议名（`https://`、`file://`），再在**剥头后的字符串**上找最后一个
  // 斜杠。这一步是 venera 规则的核心：不剥头的话，`https://` 里那两个斜杠会被当成
  // 目录分隔，`https://example.com` 这种只有主机名的地址会被切在协议头里。
  final scheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]*://').firstMatch(base);
  final offset = scheme?.end ?? 0;
  final relativeSlash = base.substring(offset).lastIndexOf('/');
  // 斜杠必须「后面还有内容」才算目录边界：
  // * `.../index.json`、`.../repo` → 有内容，取「最后一个斜杠之前的部分」；
  // * `https://example.com` → 剥头后没有斜杠（-1），落到下面补斜杠。
  if (relativeSlash >= 0) {
    // ⚠️ 下标是剥头后的位置，必须加上 offset 才能对原始字符串正确切片。
    final cut = offset + relativeSlash + 1;
    return '${base.substring(0, cut)}$name';
  }
  // 裸域名 / 只有主机名：补一个分隔符。
  return '$base/$name';
}

/// 一个仓库条目在**本机**的安装状态（UI 直接按它决定按钮形态）。
enum RepositoryEntryState {
  /// 没装过。
  notInstalled,

  /// 已装且版本相同（或仓库没写版本号，无从比较）。
  upToDate,

  /// 已装，仓库版本更高。
  updatable,
}

/// 仓库里一个条目 + 它在本地安装索引里的状态。
class RepositoryEntryStatus {
  const RepositoryEntryStatus({
    required this.entry,
    required this.state,
    this.installedVersion,
  });

  final SourceRepoEntry entry;
  final RepositoryEntryState state;

  /// 本地已装版本（未安装时为 null）。
  final String? installedVersion;

  bool get isInstalled => state != RepositoryEntryState.notInstalled;
  bool get isUpdatable => state == RepositoryEntryState.updatable;
}

/// 计算仓库条目相对本地安装索引的状态。
///
/// [installedVersions] 是 `key → 本地版本`；不在表里就是「没装」。只按**版本号**
/// 判断能升不能升，不看文件名/URL——源文件里的 `url` 与仓库地址可以不同，用它判断
/// 会把「仓库换了托管地址」误判成「没更新」。
RepositoryEntryState repositoryEntryState(
  SourceRepoEntry entry,
  Map<String, String> installedVersions,
) {
  final installed = installedVersions[entry.key];
  if (installed == null) return RepositoryEntryState.notInstalled;
  return compareSourceVersion(entry.version, installed) > 0
      ? RepositoryEntryState.updatable
      : RepositoryEntryState.upToDate;
}

/// 给仓库列表套上本地状态（保持仓库里的顺序）。
List<RepositoryEntryStatus> annotateRepository(
  List<SourceRepoEntry> entries,
  Map<String, String> installedVersions,
) =>
    [
      for (final entry in entries)
        RepositoryEntryStatus(
          entry: entry,
          state: repositoryEntryState(entry, installedVersions),
          installedVersion: installedVersions[entry.key],
        ),
    ];

/// 源版本号比较：返回 <0 表示 [a] 比 [b] 旧，0 相等，>0 更新。
///
/// ## 为什么不用 `AppUpdateVersion`
///
/// 那是**应用发版**的严格 SemVer 解析器，对 `1.0.6.1` 这类四段版本、`1.1` 这类
/// 两段版本都会抛 `FormatException`——而源里的版本号恰恰这两种都常见。
///
/// ## 口径
///
/// 按 `. - +` 分段、逐段比较：两边都是数字按数值比（`1.10 > 1.9`）；一边数字一边
/// 文字时**数字更大**（`1.0 > 1.0-beta`，与 SemVer 的预发布语义一致）；两边都是
/// 文字按小写字典序。缺段按 `0` 补齐（`1.2 == 1.2.0`），前置 `v` 忽略。
///
/// 与 `components/source_actions.dart` 的 `compareSourceVersion` **语义相同**：
/// 那边是 UI 层用的同名实现（标题行「更新」按钮判「有没有新版本」），本文件不能
/// 反向 import UI 层，所以各留一份。两份的测试都覆盖了同样的边界；若将来改口径
/// 必须两边同时改（`test/source_repository_test.dart` 的「版本比较」组逐条对照）。
int compareSourceVersion(String a, String b) {
  List<String> parts(String value) => value
      .trim()
      .replaceFirst(RegExp(r'^[vV]'), '')
      .split(RegExp(r'[.\-+]'))
      .where((part) => part.isNotEmpty)
      .toList();
  final left = parts(a);
  final right = parts(b);
  final length = left.length > right.length ? left.length : right.length;
  for (var i = 0; i < length; i++) {
    final l = i < left.length ? left[i] : '0';
    final r = i < right.length ? right[i] : '0';
    final ln = int.tryParse(l);
    final rn = int.tryParse(r);
    if (ln != null && rn != null) {
      if (ln != rn) return ln.compareTo(rn);
      continue;
    }
    if (ln != null) return 1;
    if (rn != null) return -1;
    final compared = l.toLowerCase().compareTo(r.toLowerCase());
    if (compared != 0) return compared;
  }
  return 0;
}

/// 检查更新的结果。
///
/// 三态语义与 venera `checkComicSourceUpdate` 一致：
/// - [status] `-1` = 网络/解析失败；
/// - `0` = 没有可更新的源（或本地一个源都没装）；
/// - `>0` = 有 N 个源可更新，具体见 [updates]。
class SourceUpdateCheck {
  const SourceUpdateCheck({
    required this.status,
    this.updates = const <String, SourceUpdateInfo>{},
    this.error,
  });

  /// -1 / 0 / N。
  final int status;

  /// `key → 新版本信息`（含仓库里那条的下载地址，避免更新时再拉一次列表）。
  final Map<String, SourceUpdateInfo> updates;

  /// 失败原因（仅 status == -1 时有值，用于日志与提示）。
  final String? error;

  bool get isNetworkError => status < 0;
  bool get hasUpdates => status > 0;

  /// 可更新的 key（稳定排序，避免每次提示的顺序随机）。
  List<String> get keys {
    final list = updates.keys.toList()..sort();
    return list;
  }

  @override
  String toString() => 'SourceUpdateCheck(status: $status, ${updates.length} updates)';
}

/// 一条可更新项：仓库条目 + 本地当前版本。
class SourceUpdateInfo {
  const SourceUpdateInfo({
    required this.entry,
    required this.currentVersion,
  });

  final SourceRepoEntry entry;

  /// 本地已装版本（可能是空串：老索引没记版本号）。
  final String currentVersion;

  /// 更新后应显示的版本。
  String get nextVersion => entry.version;

  @override
  String toString() =>
      'SourceUpdateInfo(${entry.key}: $currentVersion -> ${entry.version})';
}

/// 从仓库 JSON 文本解析出错条目：结构不对时抛出 [FormatException]（调用方
/// 统一映射成「仓库格式不对」）。
///
/// 容错分两层（见文件头）：**条目级**坏数据丢弃（不抛），**文档级**结构不对
/// （根不是数组）才抛——把「服务器返回了一个 HTML 错误页」当成「仓库里没有源」
/// 会让用户以为是空仓库。
List<SourceRepoEntry> parseSourceRepository(String jsonText) {
  final Object? decoded;
  try {
    decoded = jsonDecode(jsonText);
  } on FormatException catch (error) {
    throw FormatException('仓库内容不是合法 JSON：${error.message}');
  }
  if (decoded is! List) {
    throw const FormatException('仓库内容必须是数组');
  }
  final entries = <SourceRepoEntry>[];
  final seen = <String>{};
  var dropped = 0;
  for (final item in decoded) {
    final entry = SourceRepoEntry.tryParse(item);
    if (entry == null) {
      dropped++;
      continue;
    }
    // 同一 key 重复出现时保留第一条：按 key 判「装没装」的整条链路都假定 key
    // 唯一，重复会让列表里出现两个同名项、两个不同的「安装」按钮。
    if (!seen.add(entry.key)) {
      dropped++;
      continue;
    }
    entries.add(entry);
  }
  if (dropped > 0) {
    Log.warning('源仓库', '仓库里有 $dropped 条条目缺少 key / 重复，已跳过');
  }
  return entries;
}

/// 测试用：替换仓库拉取用的 Dio（传 null 恢复 `logDio()`）。
///
/// 为什么需要这个 seam：`fetchSourceRepository` 必须走应用统一的 `logDio()`
/// （尊重代理设置、带重试），UI 测试又不能联网，只能把 HTTP 层换掉。把整条
/// 请求链路 mock 掉反而测不到「状态码 → 三态」的映射，所以只换 adapter 级别
/// 的实现（见 `test/source_repository_page_test.dart` 的假 adapter）。
Dio? debugSourceRepositoryDio;

/// 拉取并解析一个源仓库。
///
/// ## 网络口径
///
/// 复用应用统一的 `logDio()`（尊重「设置 → 网络 → 手动代理」，带
/// `RetryHttpClientAdapter`）。`noRetry: true` 关掉单请求重试——「刷新仓库」是
/// 用户主动操作，失败后他自己会再点一次，自动重试只会让错误提示晚 2–3 秒出现。
///
/// ## 失败语义
///
/// 抛异常（网络错误、非 2xx、JSON 结构不对、空内容）。调用方把它映射成 UI 上
/// 明确的一句话，**不在这里吞**：吞成空列表会把「仓库挂了」显示成「仓库里没有源」。
///
/// [dio] 只给测试注入；生产路径永远用 `logDio()`。
Future<List<SourceRepoEntry>> fetchSourceRepository(
  String listUrl, {
  Dio? dio,
}) async {
  final url = normaliseSourceListUrl(listUrl);
  // 优先级：显式入参（纯逻辑测试）> 测试 seam（UI 测试）> 生产 logDio()。
  final client = dio ?? debugSourceRepositoryDio ?? logDio();
  final response = await client.get<String>(
    url,
    options: Options(
      responseType: ResponseType.plain,
      // 仓库是「有哪些源、哪个版本」的权威表；吃缓存会让用户刚发的版本看不到。
      headers: const {'cache-time': 'no'},
      extra: const {'noRetry': true},
      receiveTimeout: const Duration(seconds: 30),
    ),
  );
  // ⚠️ `validateStatus` 不能写在 `Options` 里：`logDio()` 的
  // `MyLogInterceptor.onRequest` 会用 `copyWith(validateStatus: _.validateStatus)`
  // 把它**重置回 Dio 默认值**（只认 2xx），于是 4xx/5xx 在拦截器里就被抛成
  // `badResponse`，下面的「显式判断状态码」分支永远走不到。放在这里的回调
  // 只处理「请求已拿到响应」之后的语义，状态码判断照旧显式做。
  final status = response.statusCode ?? 0;
  final data = response.data;
  if (status < 200 || status >= 300) {
    throw SourceRepositoryException('仓库返回 HTTP $status（$url）');
  }
  if (data == null || data.trim().isEmpty) {
    throw SourceRepositoryException('仓库内容为空（$url）');
  }
  try {
    return parseSourceRepository(data);
  } on FormatException catch (error) {
    throw SourceRepositoryException('${error.message}（$url）');
  }
}

/// 源仓库操作失败（网络 / HTTP / 格式）。UI 用它的一句话 [message] 直接提示。
class SourceRepositoryException implements Exception {
  const SourceRepositoryException(this.message);

  final String message;

  @override
  String toString() => 'SourceRepositoryException: $message';
}

/// 检查已安装的 JS 源是否有可更新版本。
///
/// [installedVersions] 是 `key → 本地版本`（一般直接传 `JsSources.index` 里各源的
/// version）。**刻意不在这里 import `JsSources`**：本文件是纯逻辑层，它被测试直接
/// 调用时不该连带初始化 JS 引擎的静态状态；取索引的职责留在 `SourceActions`。
///
/// 返回语义与 venera `checkComicSourceUpdate` 一致（见 [SourceUpdateCheck]）：
/// - 本机一个源都没有 → `status: 0`（不发请求，语义上「没有可更新的」）；
/// - 请求 / 解析失败 → `status: -1`；
/// - 正常 → 有更新的 N 条。
Future<SourceUpdateCheck> checkSourceUpdates({
  required Map<String, String> installedVersions,
  String? listUrl,
  Dio? dio,
}) async {
  if (installedVersions.isEmpty) {
    return const SourceUpdateCheck(status: 0);
  }
  final url = normaliseSourceListUrl(listUrl ?? readSourceListUrl());
  final List<SourceRepoEntry> entries;
  try {
    entries = await fetchSourceRepository(url, dio: dio);
  } catch (error) {
    Log.warning('源仓库', '检查更新失败：$error');
    return SourceUpdateCheck(status: -1, error: '$error');
  }
  final updates = <String, SourceUpdateInfo>{};
  for (final entry in entries) {
    final current = installedVersions[entry.key];
    if (current == null) continue;
    if (compareSourceVersion(entry.version, current) <= 0) continue;
    updates[entry.key] = SourceUpdateInfo(entry: entry, currentVersion: current);
  }
  if (updates.isEmpty) return const SourceUpdateCheck(status: 0);
  return SourceUpdateCheck(status: updates.length, updates: updates);
}