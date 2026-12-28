// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/log.dart';

import 'favorite_data.dart';
import 'models.dart';
import 'search_option_list.dart';

/// 一个已安装 JS 源的元信息（来自 installations.json）。
class JsSourceRecord {
  const JsSourceRecord({
    required this.key, required this.name, required this.version,
    required this.minAppVersion, required this.url, required this.installedAt,
    this.sourceUrl, this.declaredSettings = const {}, this.declaredCapabilities = const [],
    this.account, this.declaredSearchOptions = const [], this.explorePages,
    this.category, this.enableTagsTranslate = false, this.favorites,
    this.translations,
  });
  final String key; // 源内部 key，如 'jm'；索引与磁盘文件都按它定位
  final String name, version, minAppVersion, url;
  final DateTime installedAt;
  final String? sourceUrl; // 导入来源；手工安装为 null
  /// 源声明的 settings（`{ 键: { title, type, default, ... } }`）。**必须持久化**：
  /// `loadSetting` 的回退链是「`.data` 用户值 → 这里的 `default` → 抛错」，
  /// 丢了它 `jm` 这类源第一次读设置就崩。
  final Map<String, Map<String, dynamic>> declaredSettings;
  final List<String> declaredCapabilities; // search/comic/explore/account/...

  /// 源声明的账号能力（登录方式 / 注册页 URL 等）。
  ///
  /// **只存元信息，不存 JS 函数**（函数无法序列化，见 [JsAccountCapability] 的说明）。
  /// 老版本装的源没有这一项，解析出来是 null。**这时的兜底在运行期**，不在本类：
  /// 用户打开该源的登录入口时由 `ComicSource.accountCapabilityFor` 建一次引擎
  /// 现探（结果按 jsKey 缓存），探到的能力只放内存、不写回索引——写回需要重写
  /// 整份 installations.json，而 `ComicSource.init()` 在启动路径上，不该为元信息
  /// 多一轮磁盘写入。
  final JsAccountCapability? account;

  /// 源在 `search.optionList` 里声明的搜索选项组（分类 / 排序 / 语言 …）。
  ///
  /// **必须持久化**，理由与 [declaredSettings] 相同但更硬：搜索页要在**首帧**
  /// 就画出选项组，现场建引擎探测会让每次进入搜索页都等一次引擎初始化，冷启动
  /// 时 30 个源逐个探更是卡死启动。落进索引后首帧直接可读，探测只作为**老源
  /// 升级**的补数据手段（见 `ComicSource.upgradeLegacyJsSearchOptions`）。
  ///
  /// 老版本装的源没有这一项 → 空列表，运行期降级成「没有自定义选项」，
  /// 不崩也不阻塞搜索（只是少一排按钮）。
  final List<SearchOptionDeclaration> declaredSearchOptions;

  /// 源声明的探索页结构（`{title, type}`，见 [JsExplorePageRecord]）。
  ///
  /// ## 三态语义（这是「老源也能出现在探索页」的关键）
  ///
  /// - `null`：**老版本装的源**，索引里没有这个字段，结构未知。探索注册时
  ///   先按「源名占位」注册一个入口，首次打开时用引擎现探并写回索引；
  /// - `[]`：明确解析/探测过，源没有可用的 `explore` 页（不注册探索入口）；
  /// - 非空：安装期从 `explore` 数组读到的静态结构，注册时直接建描述符。
  ///
  /// 为什么必须持久化：`ExploreBindings.install()` 在启动路径上**同步**组装
  /// Provider，不能为几十个源各建一个 JS 引擎去读结构。装源时读一次、落进索引，
  /// 之后每次冷启动都是纯内存读取。
  final List<JsExplorePageRecord>? explorePages;

  /// 源声明的分类目录结构（venera `category` + `categoryComics` 的静态部分）。
  ///
  /// ## 三态语义（与 [explorePages] 一致）
  ///
  /// - `null`：老版本装的源（索引里没有这个字段）或安装期探测失败 → 结构未知。
  ///   能力位声明了 `category` 的源会给一个占位「分类」页签，首次打开时用引擎
  ///   补探并写回索引；
  /// - `JsCategoryDeclaration.none`：明确没有分类目录（不建页签）；
  /// - 其它：安装期/静态解析到的结构；`needsProbe == true` 表示只拿到一部分
  ///   （`Object.values(...)` 表达式、动态 loader），打开时再补。
  ///
  /// 为什么必须持久化：分类页签要在**启动路径**上同步装配描述符；为几十个源各建
  /// 一个 JS 引擎去读结构会把启动拖垮。装源/升级时读一次，之后纯内存。
  final JsCategoryDeclaration? category;

  /// 源是否声明 `comic.enableTagsTranslate: true`（venera 同名声明）。
  ///
  /// 装源时从源实例的 `comic` 对象里读出并持久化；读不到（老源 / 源没写）就是
  /// false —— 与 venera 的 `_getValue("comic.enableTagsTranslate") ?? false` 同口径。
  /// 只有 ehentai / hitomi / nhentai 这类标签本身是英文、有官方译名表的源才声明
  /// true；对所有 JS 源一律开翻译会把中文标签源（hcomic / komga）的原文也拿去
  /// 查表，指不定换成别的词。
  ///
  /// 为什么不做运行期懒探测：这是个纯布尔声明，装源时临时引擎已经在跑，顺带读
  /// 一次零成本；而运行期探测要为用户打开详情页再建一次引擎，收益不成比例。
  /// 老源（索引里没这一位）按 false 处理 —— 代价只是不翻译，重装即恢复。
  final bool enableTagsTranslate;

  /// 源声明的 `favorites`（网络收藏）能力结构，见 [JsFavoritesDeclaration]。
  ///
  /// ## 三态语义（与 [explorePages] / [category] 一致）
  ///
  /// - `null`：老版本装的源（索引里没这个字段）→ 未知。注册层会用索引里的能力位
  ///   （`declaredCapabilities` 含 `favorites`）给一个**乐观**的声明（声明里列出的
  ///   方法先按存在处理），首次真正打开该源网络收藏时若调用失败会自动修正；
  /// - `canList == false`：明确没有可用的收藏加载方法（不挂 [FavoriteData]）；
  /// - 其它：安装期探测到的真实结构。
  ///
  /// 为什么必须持久化：网络收藏页的源标签集合是
  /// `ComicSource.sources.where((s) => s.favoriteData != null)`，而 `favoriteData`
  /// 在 `refreshJsSourceRegistrations()` 里组装 —— 那是启动路径上的**同步**代码，
  /// 不能为几十个源各建一个 JS 引擎去问「你有没有 favorites」。
  final JsFavoritesDeclaration? favorites;

  /// 源自带的翻译表（venera JS API 的 `translation` 字段）：
  /// `locale → 原文 → 译文`，见 `source_translation.dart`。
  ///
  /// ## 三态语义（与 [explorePages] 一致，但**空表有意义**）
  ///
  /// - `null`：**老版本装的源**，索引里没有这个字段 → 结构未知。装载期
  ///   （`JsSources.load` 的升级步骤）会从磁盘 `.js` 文本静态补解析并写回；
  /// - `{}`：已确认源里没有可用译文（源没写 `translation`，或只写了空对象）；
  /// - 非空：安装期从源实例读到的真表。
  ///
  /// **必须持久化**：设置面板每次展开都要翻译标题 / 选项 / 按钮，不能为此建一次
  /// 引擎；而且翻译是纯展示数据，装源时读一次就够，没必要每次冷启动重扫源文件。
  ///
  /// ⚠️ 只存字符串（[normalizeSourceTranslations] 过滤）：源里的 `translation`
  /// 与 `settings` 不同，正常情况全是字符串；但源文件是不可信输入，万一写成函数，
  /// 整包塞进索引会让 `saveIndex` 在 `jsonEncode` 时抛错。
  final Map<String, Map<String, String>>? translations;

  Map<String, dynamic> toJson() => {
        'key': key, 'name': name, 'version': version, 'minAppVersion': minAppVersion, 'url': url,
        'installedAt': installedAt.toUtc().toIso8601String(), 'sourceUrl': sourceUrl,
        'declaredSettings': declaredSettings, 'declaredCapabilities': declaredCapabilities,
        if (account != null && !account!.isEmpty) 'account': account!.toJson(),
        // 空数组不写：几十个源的索引里全是 `"searchOptions": []` 只是噪声，
        // 读侧缺省成空列表，语义完全一致。
        if (declaredSearchOptions.isNotEmpty)
          'searchOptions': [for (final d in declaredSearchOptions) d.toJson()],
        // 空数组照写（与 searchOptions 相反）：`[]` 与「字段缺失（null）」在
        // 探索注册路径上语义不同，必须能区分「明确没有 explore」与「老索引未知」。
        if (explorePages != null)
          'explorePages': [for (final p in explorePages!) p.toJson()],
        // 分类声明同理：`none` 也照写，才能区分「明确没有分类」与「老索引未知」。
        if (category != null) 'category': category!.toJson(),
        // false 不写：绝大多数源都是 false，几十个源的索引里全是
        // `"enableTagsTranslate": false` 只是噪声；读侧缺省就是 false。
        if (enableTagsTranslate) 'enableTagsTranslate': true,
        // 收藏能力：声明了才写（绝大多数源没有 favorites）。与 explorePages 的
        // 「空数组照写」不同——这里没有「明确没有」与「未知」必须区分的场景，
        // 写 null 就是未知，读侧缺省也是未知。
        if (favorites != null) 'favorites': favorites!.toJson(),
        // 空表照写（与 explorePages 同理）：`{}` 与「字段缺失（null）」在装载期
        // 升级判定里语义不同——null 会触发读源文件补解析，`{}` 表示已确认没有。
        if (translations != null) 'translations': translations!,
      };
  /// 解析索引里的一条：`key` 非法返回 null（调用方隔离该条），其余字段缺省成空值。
  static JsSourceRecord? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final key = raw['key'];
    if (key is! String || key.isEmpty) return null;
    return JsSourceRecord(key: key,
        name: _text(raw['name']), version: _text(raw['version']),
        minAppVersion: _text(raw['minAppVersion']), url: _text(raw['url']),
        installedAt: _time(raw['installedAt']),
        sourceUrl: raw['sourceUrl'] is String ? raw['sourceUrl'] as String : null,
        declaredSettings: _declaredSettings(raw['declaredSettings']),
        declaredCapabilities: _caps(raw['declaredCapabilities']),
        account: JsAccountCapability.tryParse(raw['account']),
        declaredSearchOptions: _declaredSearchOptions(raw['searchOptions']),
        // 区分「字段缺失」与「空数组」：前者是老索引（结构未知），后者是明确没有。
        explorePages: raw.containsKey('explorePages')
            ? JsExplorePageRecord.tryParseList(raw['explorePages'])
            : null,
        // 分类声明同理：字段存在（哪怕只有 `parts: []`）才是「明确结论」。
        category: raw.containsKey('category')
            ? JsCategoryDeclaration.tryParse(raw['category'])
            : null,
        // 缺省即 false：老索引没有这一位，源没声明也是 false，两者不需要区分。
        enableTagsTranslate: raw['enableTagsTranslate'] == true,
        // 字段缺失 → null（未知），由注册层按能力位给乐观声明。
        favorites: JsFavoritesDeclaration.tryParse(raw['favorites']),
        // 字段缺失 → null（老索引），装载期静态补解析；存在（哪怕空表）即已知。
        translations: _translations(raw['translations']),
      );
  }

  /// 复制并替换部分字段；只给「后补元信息」这类场景用（搜索选项 / 探索页结构）。
  ///
  /// 为什么不写全套参数的 copyWith：本类字段只增不减，整套 copyWith 每加字段
  /// 都要同步改一遍、漏一个就是静默丢数据。这里只处理需要替换的那几个键，
  /// 其余原样带过去。
  JsSourceRecord copyWith({
    List<SearchOptionDeclaration>? searchOptions,
    List<JsExplorePageRecord>? explorePages,
    JsCategoryDeclaration? category,
    bool? enableTagsTranslate,
    JsFavoritesDeclaration? favorites,
    /// 设置声明：老索引里可能是一份**空的 / 残缺的**声明（安装期没读全），
    /// 拿到引擎或读源文件后可以补回来。补写时调用方负责保证非空。
    Map<String, Map<String, dynamic>>? declaredSettings,
    /// 翻译表：老索引里没有这一项（null），装载期静态补解析后写回。见字段注释。
    Map<String, Map<String, String>>? translations,
  }) =>
      JsSourceRecord(
        key: key,
        name: name,
        version: version,
        minAppVersion: minAppVersion,
        url: url,
        installedAt: installedAt,
        sourceUrl: sourceUrl,
        declaredSettings: declaredSettings ?? this.declaredSettings,
        declaredCapabilities: declaredCapabilities,
        account: account,
        declaredSearchOptions: searchOptions ?? declaredSearchOptions,
        explorePages: explorePages ?? this.explorePages,
        category: category ?? this.category,
        enableTagsTranslate: enableTagsTranslate ?? this.enableTagsTranslate,
        favorites: favorites ?? this.favorites,
        translations: translations ?? this.translations,
      );

  /// 解析 `searchOptions` 数组；坏条目单独丢弃，不让一条声明毁掉整个索引。
  static List<SearchOptionDeclaration> _declaredSearchOptions(Object? raw) {
    if (raw is! List) return const <SearchOptionDeclaration>[];
    final out = <SearchOptionDeclaration>[];
    for (final item in raw) {
      final parsed = SearchOptionDeclaration.tryParse(item);
      if (parsed != null) out.add(parsed);
    }
    return out;
  }

  /// 解析索引里的 `translations`：`locale → 原文 → 译文`。
  ///
  /// 字段缺失（null）返回 null = 老索引、结构未知；字段存在但内容不是对象也返回
  /// null（损坏 → 交给装载期从 .js 重新补，而不是当成「明确没有」永久放弃）。
  static Map<String, Map<String, String>>? _translations(Object? raw) {
    if (raw is! Map) return null;
    final out = <String, Map<String, String>>{};
    for (final localeEntry in raw.entries) {
      final locale = '${localeEntry.key}'.trim();
      final table = localeEntry.value;
      if (locale.isEmpty || table is! Map) continue;
      final strings = <String, String>{};
      for (final entry in table.entries) {
        final key = '${entry.key}';
        final value = entry.value;
        if (key.isNotEmpty && value is String) strings[key] = value;
      }
      if (strings.isNotEmpty) out[locale] = strings;
    }
    return out;
  }
}

/// 安装索引 + 文件读写的唯一入口：只负责磁盘，不做 JS 解析（解析由调用方用
/// JsEngineHost 做完再传进来）。构造不碰磁盘，路径约定留在接线处。
class JsSourceStore {
  JsSourceStore(this.rootDir);
  /// `<dataPath>/js_sources` 下的存储根。
  final Directory rootDir;
  /// 写操作串行队列：`writeDataValue` 是「读-改-写」，并发会互相覆盖丢键。
  Future<void> _tail = Future<void>.value();
  /// 读索引；文件不存在或损坏返回空表（不抛错：坏文件不能让 app 起不来）。
  Future<Map<String, JsSourceRecord>> loadIndex() async {
    final raw = await _readJson(_indexFile, 'JS源索引');
    final sources = raw is Map ? raw['sources'] : null;
    if (raw is! Map || sources is! Map) return {};
    if (raw['version'] != 1) Log.warning('JS源索引', '版本 ${raw['version']} 不认识，尽力解析');
    final records = <String, JsSourceRecord>{
      for (final e in sources.entries)
        if (JsSourceRecord.tryParse(e.value) case final record?) record.key: record,
    };
    if (records.length != sources.length) Log.warning('JS源索引', '隔离 ${sources.length - records.length} 条无效记录');
    return records;
  }
  Future<void> saveIndex(Map<String, JsSourceRecord> records) => _serial(
      () => _writeAtomic(_indexFile, jsonEncode(<String, Object?>{
            'version': 1,
            'sources': {for (final r in records.values) r.key: r.toJson()},
          })));
  /// 读 `.data` 的完整 JSON；不存在或损坏返回空 Map。
  Future<Map<String, dynamic>> readData(String key) async {
    final raw = await _readJson(_file(key, '.data'), 'JS源数据');
    return raw is Map ? Map<String, dynamic>.from(raw) : {};
  }
  Future<Object?> readDataValue(String key, String dataKey) async => (await readData(key))[dataKey];
  /// 只改这一个键，其余键原样保留（`.data` 对本层是不透明 JSON，真实源还有
  /// `komga_libraries` 这类自定义键）。
  Future<void> writeDataValue(String key, String dataKey, Object? value) =>
      _serial(() async {
        final data = await readData(key); // 串行区内读：并发写不会互相丢键
        await _writeAtomic(_file(key, '.data'), jsonEncode(data..[dataKey] = value));
      });
  Future<void> deleteDataValue(String key, String dataKey) => _serial(() async {
        final data = await readData(key);
        if (data.containsKey(dataKey)) await _writeAtomic(_file(key, '.data'), jsonEncode(data..remove(dataKey)));
      });
  Future<void> writeSource(String key, String jsText) =>
      _serial(() => _writeAtomic(_file(key, '.js'), jsText));
  Future<String?> readSource(String key) async {
    final file = _file(key, '.js');
    try {
      return await file.exists() ? await file.readAsString() : null;
    } catch (error) {
      Log.error('JS源代码', '读取 $key 失败：$error');
      return null;
    }
  }
  /// 删除该源全部文件（`.js` / `.data` / `.cookies.db` / cookie 目录）；索引不在这里改。
  Future<void> removeSourceFiles(String key) => _serial(() async {
        for (final f in [_file(key, '.js'), _file(key, '.data'), _file(key, '.cookies.db')]) {
          if (!await f.exists()) continue;
          try {
            await f.delete();
          } catch (error) {
            Log.warning('JS源清理', '删除 $f 失败：$error'); // 被占用 / 重复卸载
          }
        }
        await _removeCookieDir(key); // 目录不是单文件，上面的循环覆盖不到
      });
  /// 删该源的 cookie 目录（`<root>/cookies/k_<key>/`）。路径拼法必须与
  /// `host_cookie.dart` 的 `cookieJarFor` 一致，否则删不掉——残留会让重装同一源
  /// 继续拿到旧登录态。删失败只记日志，不阻断卸载。
  Future<void> _removeCookieDir(String key) async {
    final dir = Directory(p.join(rootDir.path, 'cookies', 'k_${Uri.encodeComponent(key)}'));
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (error) {
      Log.warning('JS源清理', '删除 cookie 目录失败：$error');
    }
  }
  File get _indexFile => File(p.join(rootDir.path, 'installations.json'));
  File _file(String key, String ext) => File(p.join(rootDir.path, '${_encodeKey(key)}$ext'));
  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }
  /// 原子写：同目录先写 `<path>.tmp`（flush 落盘）再 rename 覆盖；中途断电最多留下
  /// `.tmp`，目标保持旧内容，不会出现半截 JSON。
  Future<void> _writeAtomic(File target, String contents) async {
    await target.parent.create(recursive: true);
    final temp = File('${target.path}.tmp');
    await temp.writeAsString(contents, flush: true);
    await temp.rename(target.path);
  }
  /// 读并解析 JSON；不存在、空、损坏都返回 null（损坏记日志），绝不抛错。
  Future<Object?> _readJson(File file, String title) async {
    try {
      final text = await file.exists() ? await file.readAsString() : '';
      return text.trim().isEmpty ? null : jsonDecode(text); // 空文件＝写到一半被杀
    } catch (error) {
      Log.warning(title, '读取 $file 失败，按空处理：$error');
      return null;
    }
  }
}

/// key 来自不可信的 JS：直接拼进文件名会被 `../` 穿越目录，故把 `[A-Za-z0-9_-]`
/// 之外的字符按 UTF-8 字节转成 `%xx`（`%` 也转义，单射，不撞名）。
String _encodeKey(String key) => key.isEmpty
    ? throw ArgumentError.value(key, 'key', '源 key 不能为空')
    : key.replaceAllMapped(RegExp(r'[^A-Za-z0-9_-]'),
        (m) => utf8.encode(m[0]!).map((b) => '%${b.toRadixString(16).padLeft(2, '0')}').join());
Map<String, Map<String, dynamic>> _declaredSettings(Object? raw) => raw is Map
    ? {for (final e in raw.entries) if (e.value is Map) '${e.key}': Map<String, dynamic>.from(e.value as Map)}
    : const {};
List<String> _caps(Object? raw) => raw is List ? raw.whereType<String>().toList() : const [];
String _text(Object? value) => value is String ? value : '';

/// 时间字段：非法或缺省退化成 epoch（UTC），不让一条记录整体失效。
DateTime _time(Object? value) => (value is String ? DateTime.tryParse(value) : null)?.toUtc() ??
    DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
