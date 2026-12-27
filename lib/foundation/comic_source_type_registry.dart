// 源 type ↔ sourceKey ↔ 显示名 的统一解析。
//
// 为什么需要：收藏、历史、已下载关联三处都要把落库的 `type`（int）还原成
// source key，以前各写一份硬编码表（只有 copy_manga/Komiic/ikmmh/baozi
// 四个历史源），新装的 JS 源（hitomi/wnacg/manhuagui/manga_dex/…）全部对不上，
// 表现为「来源显示 Other / other」和「已下载关联失效」。
//
// **收藏侧和历史侧的枚举值不同**（nhentai 收藏=6 历史=5，pixiv 收藏=9
// 历史=8），所以本类按 [SourceTypeDomain] 区分，不能混用一张表。
//
// ## type 不可逆，所以有第四级兜底
//
// `type` 是 `key.hashCode`，**不可逆**：拿到一个 `823512256` 永远算不回它原来
// 是 `wnacg`。前三级里「已装源反查」只遍历**已安装**的 JS 源，源一卸载就
// 永久失效。为此 `SourceTypeIndex` 在导入时（那时还能拿到 key 与 name）把
// 「type → 源标识」持久化成数据，作为本类的**第四级**兜底；卸载源时它也
// 不删记录，所以卸载后显示名与降级目标都还在。
//
// 本文件只做**纯同步解析**：不碰磁盘、不建 JS 引擎、不发网络请求。唯一的外部
// 输入是 `JsSources.installedSourceNames`（`JsSources.load()` 后由索引派生的
// 扁平只读视图）与 `SourceTypeIndex` 的内存表，因此任何调用点都可以在渲染帧里
// 直接调。`SourceTypeIndex` 首次查询时的同步懒加载也只读一个小 JSON，见该文件的
// 说明。

// foundation → comic_source 的分层依赖：同层 `venera_import_service.dart` 已按同一
// 方式引用 JS 源注册表。这里只用它取「已安装源的 key → 源声明名」。
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart' show jsKeyOfSourceKey;
import 'package:picakeep/foundation/source_type_index.dart';

/// 落库 type 属于哪一侧的枚举空间。
///
/// **两侧取值不同，必须分开**：nhentai 在收藏侧是 6、历史侧是 5；pixiv 在收藏侧
/// 是 9、历史侧是 8；历史侧 6 是 `other`、7 是 `localAlbum`，而收藏侧 7 是
/// 拷贝漫画、8 是 Komiic。把两侧混成一张表会让「历史里的 N 号」被当成「收藏里的
/// 另一号」，显示名与已下载关联同时错位。
enum SourceTypeDomain {
  /// 本地收藏（`FavoriteType.key`，`local_favorites.dart`）。
  favorite,

  /// 阅读历史（`HistoryType.value`，`history.dart`）。
  history,
}

/// 把落库的 `type`（int）解释回「哪个源、叫什么」的唯一入口。
///
/// 调用方只关心三件事，其它细节都在本类里：
/// - [displayNameOf]：给界面用的显示名；
/// - [equivalentTypesOf] / [canonicalIdentityOf]：判断「两条记录是不是同一个源」；
/// - [sourceKeyOf]：找回源 key（用于拼下载 id 候选、反查源注册表）。
///
/// ## 缓存与复杂度
///
/// [displayNameOf] 会被收藏/历史列表滚动时每帧调用几百次，所以结果都进
/// `Map`：type→key、type→显示名各一张**按 domain 分开**的表。命中 O(1)，
/// 首次计算也只做 O(已安装源数) 的哈希比较（几十个源，可忽略）。
/// 缓存只在 [invalidateCaches] 时整体清空；持久化索引的版本号变化也会触发
/// 清空（见 [_syncSourceTypeIndexRevision]）。
///
/// ## `JsSources.load()` 之前 / 源已卸载
///
/// `installedSourceNames` 在 `load()` 完成前是空 Map，此时反查不到 key（
/// 无信息可用，[sourceKeyOf] 返回 `null`，调用方走别的分支）。但**显示名不会
/// 退化成 `Other` 或裸数字**：拿不到源声明名时先查持久化索引里的显示名，再退化
/// 到 key（如 `hitomi`），最后才是 `未知来源(#<type>)`。
/// `load()` 完成 / 装源 / 卸源 / 索引变更后由 [invalidateCaches] 清空缓存，
/// 下一次渲染就是正式名字。
class ComicSourceTypeRegistry {
  ComicSourceTypeRegistry._();

  /// venera 自定义源 type 的前缀（`'custom_<源key>'.hashCode`）。
  static const String _veneraCustomTypePrefix = 'custom_';

  /// JS 源在 `ComicSource.key` 里的前缀，与 `js_source/lookup.dart` 的
  /// `jsSourceKeyPrefix` 同值。这里不 import 那份文件：本文件只需要这个字面量，
  /// 两处改动时请同时核对（`js_source/lookup.dart:15`）。
  static const String _jsSourcePrefixedKeyPrefix = 'custom_js_';

  /// 4 个历史自定义源的 key：venera 导入时就存在、落库为 `key.hashCode`。
  ///
  /// 这 4 个与「新装的 JS 源」的区别在于它们的**显示名不等于源声明名**
  /// （如 `copy_manga` 显示「拷贝漫画」），且源可能早已卸载，显示名不能随安装
  /// 状态变化，所以必须走固定别名表而不是动态反查。
  static const List<String> _legacyCustomSourceKeys = <String>[
    'copy_manga',
    'Komiic',
    'ikmmh',
    'baozi',
  ];

  /// 历史自定义源的 key → 显示名（与安装状态无关）。
  static const Map<String, String> _legacyCustomSourceNames = <String, String>{
    'copy_manga': '拷贝漫画',
    'Komiic': 'Komiic',
    'ikmmh': '爱看漫',
    'baozi': '包子漫画',
  };

  /// 收藏侧内置源：type → sourceKey（**不许改值**，已落库）。
  ///
  /// 5 是空闲槽位（历史上未使用），故收藏侧没有 5。
  static const Map<int, String> _favoriteBuiltinKeys = <int, String>{
    0: 'picacg',
    1: 'ehentai',
    2: 'jm',
    3: 'hitomi',
    4: 'htManga',
    6: 'nhentai',
    7: 'copyManga',
    8: 'komiic',
    9: 'pixiv',
  };

  /// 历史侧内置源：type → sourceKey（**不许改值**，已落库）。
  ///
  /// 与收藏侧的差异是既成事实：5 是 nhentai（收藏侧是 6）、6 是 `other`、
  /// 7 是本地图集、8 是 pixiv（收藏侧是 9）；9 在历史侧空闲。
  /// `hitomi` / `htmanga` 目前没有内置源实现，但**编号仍要保留**：
  /// 历史里存在这两个值的历史行，识别成「哪个源」是打开逻辑的判断依据。
  static const Map<int, String> _historyBuiltinKeys = <int, String>{
    0: 'picacg',
    1: 'ehentai',
    2: 'jm',
    3: 'hitomi',
    4: 'htmanga',
    5: 'nhentai',
    6: 'other',
    7: 'localAlbum',
    8: 'pixiv',
  };

  /// 收藏侧内置源的显示名（历史一直是这些中文/英文名，不能改）。
  ///
  /// 与 [_favoriteBuiltinKeys] 分开是因为 `copyManga`/`komiic` 的显示名与
  /// 4 个历史别名表重合（拷贝漫画 / Komiic），共用同一份字面量避免漂移。
  static const Map<int, String> _favoriteBuiltinNames = <int, String>{
    0: 'Picacg',
    1: 'E-Hentai',
    2: '禁漫',
    3: 'Hitomi',
    4: '绅士漫画',
    6: 'NHentai',
    7: '拷贝漫画',
    8: 'Komiic',
    9: 'Pixiv',
  };

  /// 历史侧内置源的显示名；`7: '图集'` 是本仓自定义的本地图集。
  static const Map<int, String> _historyBuiltinNames = <int, String>{
    0: 'picacg',
    1: 'ehentai',
    2: 'jm',
    3: 'hitomi',
    4: 'htmanga',
    5: 'nhentai',
    6: 'other',
    7: '图集',
    8: 'pixiv',
  };

  /// 收藏侧「key 哈希摊平表」：两套历史落库形态的 type → 自定义源 key。
  ///
  /// 7 / 8 是 Komiic 与拷贝漫画的**枚举值**（当年就是按自定义源处理），
  /// 其余是 `'<key>'.hashCode` 形态。摊平在编译期完成后查找是 O(1)，
  /// 也避免热路径上现算字符串哈希。
  static final Map<int, String> _favoriteLegacyKeyByType = _buildFavoriteLegacyTable();

  /// 历史侧「key 哈希摊平表」：历史**没有** 7/8 这样的枚举值可用。
  ///
  /// 历史枚举里 7 是本地图集、8 是 pixiv，所以 Komiic 在历史侧只有
  /// `'Komiic'.hashCode` 一种形态（`komiic_comic_page_v2.dart` 的 `onRead`
  /// 与 venera 导入的历史映射都这么写）。拷贝漫画同理，只有 hash 形态。
  static final Map<int, String> _historyLegacyKeyByType = _buildHistoryLegacyTable();

  /// `type → 自定义源 key` 缓存（含「查过、没有」的 null）。
  ///
  /// `null` 也是有效结论，因此命中判断必须用 `containsKey`，不能看取值是否为 null。
  static final Map<SourceTypeDomain, Map<int, String?>> _sourceKeyCache =
      <SourceTypeDomain, Map<int, String?>>{
    for (final domain in SourceTypeDomain.values) domain: <int, String?>{},
  };

  /// 上一次见过的 [SourceTypeIndex.revision]。
  ///
  /// 索引加载 / 写入后 revision 会变；下一次解析入口先比对，变过就清空缓存 ——
  /// 否则「索引加载前算出的数字名」会一直留在缓存里显示到进程重启。
  static int _seenSourceTypeIndexRevision = -1;

  /// `type → 显示名` 缓存。**由 [invalidateCaches] 整体清空**。
  static final Map<SourceTypeDomain, Map<int, String>> _displayNameCache =
      <SourceTypeDomain, Map<int, String>>{
    for (final domain in SourceTypeDomain.values) domain: <int, String>{},
  };

  static Map<int, String> _buildFavoriteLegacyTable() {
    final table = <int, String>{
      // 7 / 8 是这两个源的枚举值，与下面的 hash 形态指向同一个源。
      for (final entry in const <int, String>{
        7: 'copy_manga',
        8: 'Komiic',
      }.entries)
        entry.key: entry.value,
    };
    for (final key in _legacyCustomSourceKeys) {
      table[key.hashCode] = key;
    }
    return table;
  }

  static Map<int, String> _buildHistoryLegacyTable() {
    final table = <int, String>{};
    for (final key in _legacyCustomSourceKeys) {
      table[key.hashCode] = key;
    }
    return table;
  }

  static Map<int, String> _builtinKeysOf(SourceTypeDomain domain) =>
      domain == SourceTypeDomain.favorite
          ? _favoriteBuiltinKeys
          : _historyBuiltinKeys;

  static Map<int, String> _builtinNamesOf(SourceTypeDomain domain) =>
      domain == SourceTypeDomain.favorite
          ? _favoriteBuiltinNames
          : _historyBuiltinNames;

  static Map<int, String> _legacyTableOf(SourceTypeDomain domain) =>
      domain == SourceTypeDomain.favorite
          ? _favoriteLegacyKeyByType
          : _historyLegacyKeyByType;

  /// 内置源：type → sourceKey；不是内置源返回 null。
  ///
  /// 内置源的映射与是否装载 JS 源、是否安装无关，永远是固定表——收藏/历史落库
  /// 时用的就是这些编号，改表等于让旧数据全部错源。
  static String? builtinSourceKeyOf(SourceTypeDomain domain, int type) =>
      _builtinKeysOf(domain)[type];

  /// 内置源：sourceKey → type；不是本 domain 的内置源返回 null。
  ///
  /// 收藏侧的 `htManga` 与历史侧的 `htmanga` 大小写不同，这是既成落库形态的
  /// 差异（收藏 `FavoriteType` getter 叫 htManga，历史 `HistoryType` 叫 htmanga），
  /// 各自只认自己那个写法；`copyManga` 没有任何内置 type 可对应（收藏侧 7 号
  /// 在「来源识别」口径下是历史别名 `copy_manga`，见 [sourceKeyOf]）。
  static int? builtinTypeOf(SourceTypeDomain domain, String sourceKey) {
    final keys = _builtinKeysOf(domain);
    for (final entry in keys.entries) {
      if (entry.value == sourceKey) return entry.key;
    }
    return null;
  }

  /// type 对应的自定义源 key（**不含内置源**）；查不到返回 null。
  ///
  /// 查找顺序：
  /// 1. 4 个历史别名的内建表（[SourceTypeDomain.favorite] 额外含 7/8 枚举值）：
  ///    O(1)，结果与「源当前是否安装」无关；
  /// 2. 已安装 JS 源反查：把 `'custom_<jsKey>'.hashCode` 等落库形态试一遍；
  /// 3. **持久化索引**（`SourceTypeIndex`）：导入时登记的「type → 源 key」。
  ///    这是源卸载后仍能反查回 key 的唯一一级 —— `type` 是哈希、不可逆，
  ///    前两级一旦拿不到信息就永久拿不到。
  ///
  /// ⚠️ 这不只是「取显示名」用的：同源判定、去重身份、落库归一、下载 id 候选
  /// 都走它，所以返回 key 的**集合**必须与改动前一致——第 1、2 步原样保留，
  /// 第 3 步只在原先「返回 null」的那批 type 上补结果。
  ///
  /// `JsSources.load()` 之前索引为空，返回 null（无信息可用），调用方按老分支走。
  static String? sourceKeyOf(SourceTypeDomain domain, int type) {
    _syncSourceTypeIndexRevision();
    final cache = _sourceKeyCache[domain]!;
    if (cache.containsKey(type)) return cache[type];
    final key = _sourceKeyFromLegacyOrInstalled(domain, type) ??
        _sourceKeyFromPersistedIndex(domain, type);
    cache[type] = key;
    return key;
  }

  /// type → 显示名。**内置中文名 / 别名 / JS 源声明名 / 持久化索引名 / 退化 key**。
  ///
  /// 分层顺序（越靠前越稳定、越便宜）：
  /// 1. 内置源名字表：固定字面量，与安装状态无关；
  /// 2. 4 个历史别名的固定名（源可能已卸载，名字不能跟着变）；
  /// 3. 已安装 JS 源的 `name`（如「禁漫天堂」）：O(1) 查
  ///    [JsSources.installedSourceNames]；
  /// 4. **持久化索引里的显示名**（导入时从包内 `.js` 抄下来的）：源卸载后
  ///    仍能显示真名，而不是退化成裸 key 或数字；
  /// 5. 源已卸载 / `load()` 未完成 / 索引也没有：返回 key；连 key 都没有时
  ///    返回 `未知来源(#<type>)`，**绝不返回 `Other`**，也尽量不给裸数字。
  ///
  /// 结果进缓存；索引变化（装 / 卸 / `load()` 完成 / 持久化索引变更）后由
  /// [invalidateCaches] 清空，否则装完新源仍会显示缓存里的旧名字。
  static String displayNameOf(SourceTypeDomain domain, int type) {
    _syncSourceTypeIndexRevision();
    final cache = _displayNameCache[domain]!;
    final cached = cache[type];
    if (cached != null) return cached;

    final builtIn = _builtinNamesOf(domain)[type];
    if (builtIn != null) return cache[type] = builtIn;

    final sourceKey = sourceKeyOf(domain, type);
    if (sourceKey != null) {
      final alias = _legacyCustomSourceNames[sourceKey];
      if (alias != null) return cache[type] = alias;

      final installedNames = JsSources.installedSourceNames;
      final recordName = installedNames[sourceKey];
      if (recordName != null && recordName.isNotEmpty) {
        return cache[type] = recordName;
      }
      final normalized = normalizeSourceKey(sourceKey);
      final normalizedName = installedNames[normalized];
      if (normalizedName != null && normalizedName.isNotEmpty) {
        return cache[type] = normalizedName;
      }
      // 源已卸载：用导入时抄下来的真名（索引里的 displayName）。
      final indexedName = _indexedDisplayName(type);
      if (indexedName != null) return cache[type] = indexedName;
      // 索引里也没有名字：显示 key（'hitomi'），比 "Other" 有用得多。
      return cache[type] = normalized;
    }

    // 连源 key 都认不出（未知旧枚举 / 包内没带该源的 .js）：
    // 显示友好文案 + 原始 type，既不会让用户面对裸数字，又便于排查。
    return cache[type] = '未知来源(#$type)';
  }

  /// 等价 type 集合（用于「同一来源」判定）。
  ///
  /// 同一个源在库里有多种落库形态，必须一并认成同源，否则同一作品会被判成
  /// 两个来源（收藏徽标不亮、下载记录认领失败）：
  /// - 历史别名 `copy_manga` / `Komiic` / `ikmmh` / `baozi` 的 `key.hashCode`；
  /// - 收藏侧的枚举值 7 / 8 与上面对应的 hash 形态；
  /// - JS 源的 `custom_<key>` 与 `custom_js_<key>` 两种哈希。
  ///
  /// 另外 Pixiv 曾被 `CustomDownloadedItem` 的通用 `sourceKey.hashCode` 形态
  /// 落过库，收藏侧把 `'pixiv'.hashCode` 也看作同一个源（**只有 pixiv 有这条
  /// 兼容**，其它内置源没有历史 hash 形态）。
  static Set<int> equivalentTypesOf(SourceTypeDomain domain, int type) {
    final keys = <int>{type};
    if (domain == SourceTypeDomain.favorite) {
      if (type == _favoritePixivType || type == _pixivSourceKeyHash) {
        keys.add(_favoritePixivType);
        keys.add(_pixivSourceKeyHash);
      }
    }
    final sourceKey = sourceKeyOf(domain, type);
    if (sourceKey != null) {
      keys.add(sourceKey.hashCode);
      _addJsSourceTypeVariants(keys, sourceKey);
      if (domain == SourceTypeDomain.favorite) {
        final legacyKey = _favoriteLegacyKeyByType[type];
        // 7 / 8 的枚举值必须与对应的 hash 形态互通；反向也成立（上一步已加 hash）。
        if (legacyKey != null) keys.add(legacyKey.hashCode);
        if (type == 7) keys.add('copy_manga'.hashCode);
        if (type == 8) keys.add('Komiic'.hashCode);
      }
    }
    return keys;
  }

  /// 归一身份（用于去重 / 比较 / 分组）。
  ///
  /// 用**归一后的源 key** 而不是原始 type：同一源的不同哈希形态要落成同一个
  /// 字符串，否则收藏去重和分组会把它们当成两个源。内置源用 `type:<n>`，
  /// 自定义源用 `custom:<key>`，未知 type 保留 `type:<n>`。
  static String canonicalIdentityOf(SourceTypeDomain domain, int type) {
    if (domain == SourceTypeDomain.favorite &&
        (type == _favoritePixivType || type == _pixivSourceKeyHash)) {
      return 'type:$_favoritePixivType';
    }
    final sourceKey = sourceKeyOf(domain, type);
    if (sourceKey != null) return 'custom:${normalizeSourceKey(sourceKey)}';
    return 'type:$type';
  }

  /// 落库时用的 type：自定义源一律写成 `归一后 key` 的 hashCode，内置源原样保留。
  ///
  /// 为什么必须归一：同一个源换一种形态落库，下次读出来就认不出是它。
  ///
  /// ## 为什么不查持久化索引（重要）
  ///
  /// 归一化**只走前两级**（历史别名表 → 已装源反查），不查 [SourceTypeIndex]：
  /// - 索引是「历史上这个 type 属于哪个源」的**只读展示依据**，不是落库规则；
  /// - 若让它参与改写，同一份数据的落库形态会随「索引有没有这条记录」而变，
  ///   而「venera 原始 type」本身就是一种合法落库形态（来源识别失败的行）——
  ///   改写它没有任何收益，却可能搅动去重、下载 id 候选与封面属主三条链路；
  /// - 反过来的收益也不存在：索引里有记录的形态（`custom_<key>` / 裸 key /
  ///   `custom_js_<key>`）都被四级反查认得出，不需要再归一到同一串。
  static int storageTypeOf(SourceTypeDomain domain, int type) {
    final sourceKey = _sourceKeyFromLegacyOrInstalled(domain, type);
    return sourceKey?.hashCode ?? type;
  }

  /// 把 `custom_<key>` / `custom_js_<key>` / 裸 key 归一成**裸源 key**。
  ///
  /// 两种前缀都要剥：venera 包内 `.js` 文件解析出的候选 key 取决于源作者的写法，
  /// 导入侧落库用的是这份候选，而 `JsSources.index` 的 key 由安装器从源实例上
  /// 读出——两者可能一个带 `custom_js_` 一个不带。归一后才能拿去查名字 / 拼候选。
  ///
  /// 剥完为空时返回原串（不返回空串，否则显示名会出现空白）。
  static String normalizeSourceKey(String sourceKey) {
    var key = sourceKey;
    if (key.startsWith(_veneraCustomTypePrefix)) {
      key = key.substring(_veneraCustomTypePrefix.length);
    }
    if (key.startsWith(_jsSourcePrefixedKeyPrefix)) {
      key = key.substring(_jsSourcePrefixedKeyPrefix.length);
    }
    return key.isEmpty ? sourceKey : key;
  }

  /// 历史自定义源的 key 列表（`copy_manga` 等 4 个）。
  ///
  /// 公开给「拼下载 id 候选」用：历史行早期一律按 `<key>-<target>` 造候选，
  /// 这 4 个前缀必须始终出现在候选里，否则老记录认不出本地下载。
  static List<String> get legacyCustomSourceKeys =>
      List<String>.unmodifiable(_legacyCustomSourceKeys);

  /// 该收藏 type 是否属于内置源、或与内置源撞名的旧 hash 形态（7/8/9 与
  /// `'Komiic'.hashCode` / `'pixiv'.hashCode` / `'copy_manga'.hashCode`）。
  ///
  /// 识别 JS 批量下载与补 JS 下载候选前必须先排除，防止同名 JS 源（如
  /// jsKey='Komiic'）被用于内置 Komiic 收藏。**不排 `ikmmh`/`baozi`**——二者
  /// 是非内置旧自定义源，可以接同名 JS 源；`'custom_js_<key>'.hashCode` 等新 JS
  /// 形态也不在排除范围。纯静态集合判断，不触发任何加载。
  static bool isBuiltinOrLegacyFavoriteType(int type) =>
      builtinSourceKeyOf(SourceTypeDomain.favorite, type) != null ||
      type == 'pixiv'.hashCode ||
      type == 'Komiic'.hashCode ||
      type == 'copy_manga'.hashCode;

  /// 「归一后的裸 jsKey 哈希」（`'<jsKey>'.hashCode`）→ `custom_js_<jsKey>`；
  /// 不是已装 JS 源的裸哈希形态返回 null。
  ///
  /// 为什么需要：本地收藏写入经 [storageTypeOf] 把 type 归一成裸 key 哈希（已装源
  /// 时，例如 `'jstest'.hashCode`）；它既不是 `custom_<key>` 也不是
  /// `custom_js_<key>`，[sourceKeyOf] 按既有契约认不出。本方法只给「JS 批量目标
  /// 识别 / 候选补齐」用，**不改** [sourceKeyOf] / [equivalentTypesOf] 的既有行为。
  /// 内置与撞内置旧 hash 先由 [isBuiltinOrLegacyFavoriteType] 排除（防同名 JS 源串源）。
  static String? jsPrefixedSourceKeyForBareHash(int type) {
    if (isBuiltinOrLegacyFavoriteType(type)) return null;
    for (final jsKey in JsSources.installedSourceNames.keys) {
      if (jsKey.isNotEmpty && jsKey.hashCode == type) {
        return '$_jsSourcePrefixedKeyPrefix$jsKey';
      }
    }
    for (final jsKey in JsSources.index.keys) {
      if (jsKey.isNotEmpty && jsKey.hashCode == type) {
        return '$_jsSourcePrefixedKeyPrefix$jsKey';
      }
    }
    return null;
  }

  /// 清空内部缓存；JS 源索引变化（装 / 卸 / `load()` 完成）后调用。
  ///
  /// 只清缓存、不建任何状态：下一次 [displayNameOf] 会按当前索引重新计算。
  /// 必须公开的原因：缓存是文件级全局的，而索引变化的通知点在上层注册表那边，
  /// 没有这个入口就只能靠「索引对象是否变化」来猜，装完新源会一直显示旧名字。
  static void invalidateCaches() {
    for (final cache in _sourceKeyCache.values) {
      cache.clear();
    }
    for (final cache in _displayNameCache.values) {
      cache.clear();
    }
  }

  // -------------------------------------------------------------------------
  // 内部实现
  // -------------------------------------------------------------------------

  /// 收藏侧 Pixiv 的枚举值（= `FavoriteType.pixiv.key`）。
  static const int _favoritePixivType = 9;

  /// 运行时算出来的 `'pixiv'.hashCode`；常量表里不能插值，所以用 static final。
  static final int _pixivSourceKeyHash = 'pixiv'.hashCode;

  /// 把缓存与 [SourceTypeIndex] 的内容版本对齐；变过就清空缓存。
  ///
  /// 为什么用版本号而不是注册回调：`SourceTypeIndex` 的首次同步加载发生在
  /// [sourceKeyOf] 内部，加载完成后「加载前算出的数字名」必须立刻作废，否则会
  /// 一直显示到进程重启。版本号比对既没有 import 环，也不依赖调用方的通知时序。
  static void _syncSourceTypeIndexRevision() {
    final revision = SourceTypeIndex.revision;
    if (revision == _seenSourceTypeIndexRevision) return;
    _seenSourceTypeIndexRevision = revision;
    invalidateCaches();
  }

  /// 前两级（历史别名表 → 已装源反查）的源 key；拿不到返回 null。
  ///
  /// [storageTypeOf] 只用这两级：归一化不能依赖会随导入变化的持久化索引，
  /// 理由见 [storageTypeOf] 的说明。
  static String? _sourceKeyFromLegacyOrInstalled(
    SourceTypeDomain domain,
    int type,
  ) =>
      _legacyTableOf(domain)[type] ?? _jsSourceKeyFromInstalledSources(type);

  /// 第四级：持久化索引（`SourceTypeIndex`）里的源 key；拿不到返回 null。
  ///
  /// 内置枚举值**不走索引**：它们的语义由固定表定义（[sourceKeyOf] 的契约本来
  /// 就「不含内置源」），索引里若混进同号记录会把内置源误判成自定义源。
  static String? _sourceKeyFromPersistedIndex(
    SourceTypeDomain domain,
    int type,
  ) {
    if (builtinSourceKeyOf(domain, type) != null) return null;
    final record = SourceTypeIndex.lookup(type);
    if (record == null || record.isBuiltIn || record.sourceKey.isEmpty) {
      return null;
    }
    // 防御性归一：索引文件由本仓写入（已是裸 key），但手改/旧文件多一层保险。
    return normalizeSourceKey(record.sourceKey);
  }

  /// 索引里登记的显示名（导入时从包内 `.js` 抄下来的）；没有返回 null。
  static String? _indexedDisplayName(int type) {
    final record = SourceTypeIndex.lookup(type);
    if (record == null) return null;
    final name = record.displayName.trim();
    if (name.isNotEmpty) return name;
    final key = normalizeSourceKey(record.sourceKey);
    return key.isEmpty ? null : key;
  }

  /// 反查 type 对应的 JS 源 key（已安装源的**安装记录 key**）。
  ///
  /// 只查已装载的 [JsSources.installedSourceNames]：键与值各自在**拼好的完整
  /// 候选串**上做哈希比较（`custom_<key>` / `custom_js_<key>` 两种落库形态都试），
  /// 因此不依赖导入时用的是哪种写法。几十个源 × 两次哈希，代价可忽略。
  ///
  /// ⚠️ 两个前缀是**整体**关系，不是嵌套：`custom_` + 裸 key 与
  /// `custom_js_` + 裸 key 是两条并列的候选串。曾经误写成
  /// `'$_veneraCustomTypePrefix$_jsSourcePrefixedKeyPrefix$jsKey'`
  /// （拼出 `custom_custom_js_<key>`），导致运行期 `ComicSource.key`
  /// （`custom_js_<key>`）这一形态**永远匹配不上**，JS 源收藏只能靠导入形态认出。
  ///
  /// `JsSources.load()` 完成前索引为空 → 返回 null。名字层退化成「显示 key」，
  /// `load()` 完成后索引通知清缓存，下一次渲染就是正式名字。
  static String? _jsSourceKeyFromInstalledSources(int type) {
    for (final jsKey in JsSources.installedSourceNames.keys) {
      if (jsKey.isEmpty) continue;
      if ('$_veneraCustomTypePrefix$jsKey'.hashCode == type ||
          '$_jsSourcePrefixedKeyPrefix$jsKey'.hashCode == type ||
          // 124.26：`storageTypeOf` 会把已装 JS 源的 type 归一成「裸 jsKey 的
          // hashCode」落库（`_jsSourceKeyFromInstalledSources` 返回 jsKey →
          // storageTypeOf 取 jsKey.hashCode）。读回时也必须认这一种，否则 JS 源
          // 的本地收藏显示成「未知来源(#…)」（用户 12-27 真机：JS 源收藏到
          // 本地 → 未知来源）。
          jsKey.hashCode == type) {
        return jsKey;
      }
    }
    return null;
  }

  /// 把某个源 key 可能落库的全部 hash 形态加进 [keys]。
  ///
  /// 形态来自两处：venera 导入的 `custom_<源key>`，以及 `ComicSource.key` 的
  /// `custom_js_<源key>`。两者是**并列**候选（不是 `custom_` 再套 `custom_js_`），
  /// 见 [_jsSourceKeyFromInstalledSources] 的注释。
  ///
  /// 安装记录 key 本身若已带前缀，归一后的分支会把裸 key 形态补齐（Set 去重）。
  static void _addJsSourceTypeVariants(Set<int> keys, String sourceKey) {
    final normalized = normalizeSourceKey(sourceKey);
    final bare = jsKeyOfSourceKey(sourceKey);
    keys.add('$_veneraCustomTypePrefix$sourceKey'.hashCode);
    keys.add('$_jsSourcePrefixedKeyPrefix$sourceKey'.hashCode);
    // 124.26：落库归一后的「裸 jsKey hashCode」形态（见 storageTypeOf）。
    keys.add(sourceKey.hashCode);
    if (bare != null) keys.add(bare.hashCode);
    if (normalized != sourceKey) {
      keys.add('$_veneraCustomTypePrefix$normalized'.hashCode);
      keys.add('$_jsSourcePrefixedKeyPrefix$normalized'.hashCode);
      keys.add(normalized.hashCode);
    }
  }
}
