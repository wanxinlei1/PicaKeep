// ignore_for_file: no_leading_underscores_for_local_identifiers

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'cover_owner_bindings.dart';
import 'cover_local_owners.dart';
import 'cover_url_normalizer.dart';
import 'declarative_identity.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_search_core.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
// 「收藏 type ↔ sourceKey ↔ 显示名」的统一解析中心；本文件不再自己维护映射表。
import 'package:picakeep/foundation/comic_source_type_registry.dart';
// JS 源 key 前缀（`custom_js_`）的唯一定义处：拼下载 id 候选时必须先剥掉它。
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/storage_handlers.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:sqlite3/sqlite3.dart';

part 'local_favorites_folders.dart';
part 'local_favorites_comics.dart';
part 'local_favorites_query.dart';
part 'local_favorites_db.dart';

String getCurTime() {
  return DateTime.now()
      .toIso8601String()
      .replaceFirst("T", " ")
      .substring(0, 19);
}

String? _extractEhGalleryId(String target) {
  final index = target.indexOf('/g/');
  if (index == -1) return null;
  final start = index + 3;
  final end = target.indexOf('/', start);
  if (end == -1) return null;
  final id = target.substring(start, end).trim();
  return id.isEmpty ? null : id;
}

String? _extractHitomiId(String target) {
  final htmlMatch = RegExp(r'(\d+)(?=\.html(?:$|\\?))').firstMatch(target);
  if (htmlMatch != null) {
    return htmlMatch.group(1);
  }
  final digitsOnly = RegExp(r'^\d+$').firstMatch(target.trim());
  return digitsOnly?.group(0);
}

/// 判断两个 [FavoriteType] 是否指向同一来源。
///
/// Komiic 由本应用写入时落库 `'Komiic'.hashCode`、运行期常量为 8；`==` 按 key
/// 比较会把两者判成不同源。页面层一律用它，不要直接 `==`。
///
/// 具体「哪些 type 算同一来源」全部交给
/// [ComicSourceTypeRegistry.equivalentTypesOf] 判定（收藏侧的枚举值、4 个历史
/// 别名的 hash 形态、JS 源的两种 `custom_*` 哈希都在那里）；这里只是保留一个
/// 稳定的公开入口，避免页面层去关心落库形态。
bool isSameFavoriteSource(FavoriteType a, FavoriteType b) =>
    ComicSourceTypeRegistry.equivalentTypesOf(SourceTypeDomain.favorite, a.key)
        .contains(b.key) ||
    ComicSourceTypeRegistry.equivalentTypesOf(SourceTypeDomain.favorite, b.key)
        .contains(a.key);

/// 清空「type → 显示名 / type → 源 key」缓存；JS 源索引变化（装 / 卸 / 装载
/// 完成）后调用。
///
/// 只清缓存、不建任何状态：下一次 [FavoriteType.name] 会按当前索引重新计算。
/// 为什么必须公开：缓存是文件级全局的，而索引变化的通知点在 JS 源注册表那边，
/// 没有这个入口就只能靠「索引对象是否变化」来猜，装完新源会一直显示旧名字。
/// 真正的缓存由 [ComicSourceTypeRegistry] 持有（收藏与历史共用），本函数转发。
void invalidateFavoriteSourceNameCache() =>
    ComicSourceTypeRegistry.invalidateCaches();

void _addCandidate(Set<String> candidates, String value) {
  final v = value.trim();
  if (v.isNotEmpty) {
    candidates.add(v);
  }
}

/// 候选下载 id 的前缀形态。
///
/// 为什么一个源要给出两种前缀：自定义/JS 源的下载记录 `id` **不是** `<key>-<target>`，
/// 而是各源自己的 `<下载前缀><作品 id>`（如 wnacg 的 `Wnacg<aid>`）。而收藏条目的
/// `type` 在两种来源下是两种形态：
/// - venera 导入的收藏：`type = 'custom_<源key>'.hashCode`，`target` 是源自己的
///   作品 id（wnacg 是数字 aid）；
/// - 应用内从 JS 源详情页打开下载的收藏：`type = 'custom_js_<源key>'.hashCode`
///   （见 `ComicSource._jsAccountConfig` 同款前缀），`target` 是 `js:<带前缀key>:<id>`。
///
/// 两种都必须给出候选，否则「已下载」徽标、本地资料命中与历史进度关联都会失效。
void _addCustomFavoriteCandidates(Set<String> candidates, String target,
    [String? preferredSourceKey]) {
  final normalizedTarget = _normalizeJsFavoriteTarget(target);
  if (preferredSourceKey != null && preferredSourceKey.isNotEmpty) {
    // 优先按「裸源 key」拼：下载记录与 venera 收藏都用裸 key（`custom_` / `custom_js_`
    // 前缀不可能出现在下载 id 里）。未归一的话 JS 源会拿到 `custom_wnacg-...`，
    // 与任何真实记录都对不上。
    final bareKey = ComicSourceTypeRegistry.normalizeSourceKey(
        jsKeyOfSourceKey(preferredSourceKey) ?? preferredSourceKey);
    _addCandidate(candidates, '$bareKey-$normalizedTarget');
    // 原名形态也保留：历史/其它写入路径曾用过带前缀的 key，不能因为归一而漏掉。
    _addCandidate(candidates, '$preferredSourceKey-$normalizedTarget');
  }
  for (final key in ComicSourceTypeRegistry.legacyCustomSourceKeys) {
    _addCandidate(candidates, '$key-$normalizedTarget');
  }
}

/// 把应用内 JS 详情页写入的历史/下载 target 还原成裸作品 id。
///
/// `JsReadingData.id` 是 `js:<带前缀 sourceKey>:<作品 id>`（见
/// `pages/online_comic/js_comic_page.dart`），而下载记录的 id 用的是裸作品 id；
/// 不清掉这层包装，「已下载」与阅读进度永远对不上。
String _normalizeJsFavoriteTarget(String target) {
  final trimmed = target.trim();
  if (!trimmed.startsWith('js:')) return trimmed;
  final second = trimmed.indexOf(':', 3);
  if (second < 0 || second == trimmed.length - 1) return trimmed;
  return trimmed.substring(second + 1).trim();
}

/// 收藏条目 ↔「匹配写回后的 venera 下载行」之间的关联键（89 §14.17）。
///
/// **不是真实下载 id**：venera 导入暂存行的主键是 `venera_<sha1前16>`
/// （`venera_import_staging.dart:199-201`），匹配写回只改行 json 的
/// `sourceKey` / `comicId`，`id` 列永远不变。因此收藏侧按 target+type 拼出的
/// `nhentai123` 等真实下载 id 形态**永远命中不了** venera 行。
///
/// 两侧用同一个函数生成这个「写回身份键」，作为额外的别名/候选把二者接上：
/// - 本地库扫描写回行时把该键挂进 `LocalLibraryComicItem.aliases`
///   （`local_library_scan.dart`），`findCachedByCandidates` 就能从候选里查到它；
/// - 收藏侧在 [FavoriteItem.candidateDownloadIds] 末尾追加该键。
///
/// 键按「归一化源 key + 作品 id」精确匹配，不会把别的源/别的作品认成已下载。
/// 源 key 归一化后的大小写保留原样（两侧同源，字符串必然一致）。
String favoriteDownloadWritebackKey(String sourceKey, String comicId) {
  // 先剥 `custom_js_` 再剥 `custom_`：`ComicSourceTypeRegistry.normalizeSourceKey`
  // 只剥一次（`custom_js_x` → `js_x`），这里需要连带剥干净才能让「JS 源下载」
  // 与「venera 写回（custom_x）」两种 sourceKey 落成同一个裸 key。
  var key = sourceKey.trim();
  if (key.startsWith(jsSourceKeyPrefix)) {
    key = key.substring(jsSourceKeyPrefix.length);
  } else if (key.startsWith('custom_')) {
    key = key.substring('custom_'.length);
  }
  key = ComicSourceTypeRegistry.normalizeSourceKey(key).trim();
  final id = comicId.trim();
  if (key.isEmpty || id.isEmpty) return '';
  return 'pk-fav-wb::$key::$id';
}

/// 收藏条目 (target, type) → 写回行 (sourceKey, comicId)；推导不出可靠值返回 null。
///
/// 「宁缺勿错」：只在**能确定与写回 json 同形**时返回，否则不生成写回键——
/// 宁可徽标不显示，也不能把另一个作品/另一个源认成已下载。
/// - `sourceKey`：内置源取固定表（`builtinSourceKeyOf`），JS 源取
///   `sourceKeyOf` / 裸 hash 形态反查；
/// - `comicId`：先剥 JS 包装（`js:custom_js_<key>:<id>`）；内置源的下载 json
///   `comicId` 是站点作品 id，故收藏 target 上的 `nhentai` / `jm` / `pixiv` /
///   `komiic` / `hitomi` / `Ht` 前缀要剥掉；
/// - EH 的写回 `comicId` 是完整画廊链接（`venera_match_writer.dart:365-388`
///   的 M3 特例），收藏 target 若只存 gid-token 则推导不出同一串 → 返回 null。
(String, String)? _favoriteWritebackTarget(String target, int type) {
  final trimmed = target.trim();
  if (trimmed.isEmpty) return null;
  // 声明式引用与本地引用没有「下载记录 sourceKey+comicId」口径，不生成。
  if (trimmed.startsWith('declarative://') ||
      trimmed.startsWith('local_work::') ||
      trimmed.startsWith('local_download::') ||
      trimmed.startsWith('local_album::') ||
      trimmed.startsWith('local_archive::')) {
    return null;
  }
  final sourceKey =
      ComicSourceTypeRegistry.builtinSourceKeyOf(SourceTypeDomain.favorite, type) ??
          ComicSourceTypeRegistry.sourceKeyOf(SourceTypeDomain.favorite, type) ??
          ComicSourceTypeRegistry.jsPrefixedSourceKeyForBareHash(type);
  if (sourceKey == null) return null;
  // 写回口径（`veneraDownloadSourceKeyForDetailSource`）对内置源一律小写：
  // 旧 hash 形态（`'Komiic'.hashCode`）经历史别名表回的是 `'Komiic'`，
  // 与写回行的 `'komiic'` 大小写不同 → 键对不上（89 §14.17 验证）。
  // JS 源 key 大小写敏感（同名 `custom_js_Komiic` 与内置 Komiic 不能混），保留原样。
  final rawKey =
      ComicSourceTypeRegistry.normalizeSourceKey(sourceKey).trim();
  final normalizedKey =
      ComicSourceTypeRegistry.isBuiltinOrLegacyFavoriteType(type)
          ? rawKey.toLowerCase()
          : rawKey;
  if (normalizedKey.isEmpty) return null;

  var comicId = JsComicIdentity.comicIdOfTarget(trimmed);
  if (comicId.isEmpty) return null;
  final lowerKey = normalizedKey.toLowerCase();
  const knownPrefixes = <String, String>{
    'nhentai': 'nhentai',
    'jm': 'jm',
    'pixiv': 'pixiv',
    'komiic': 'komiic',
    'hitomi': 'hitomi',
  };
  final prefix = knownPrefixes[lowerKey];
  if (prefix != null && comicId.toLowerCase().startsWith(prefix)) {
    comicId = comicId.substring(prefix.length).replaceFirst(RegExp(r'^[-_]+'), '');
  } else if (lowerKey == 'htmanga' &&
      (comicId.startsWith('Ht') || comicId.startsWith('ht'))) {
    comicId = comicId.substring(2);
  }
  comicId = comicId.trim();
  if (comicId.isEmpty) return null;
  // EH 写回的是完整链接；收藏 target 若只剩 gid-token（无 scheme），无法对齐。
  if (lowerKey == 'ehentai') {
    final uri = Uri.tryParse(comicId);
    if (uri == null || uri.scheme.isEmpty || uri.host.isEmpty) return null;
  }
  return (normalizedKey, comicId);
}

/// JS 收藏的精确下载 id（`js_<sha256>`）候选。
///
/// 两种 target 形态：应用内详情页收藏 = `js:custom_js_<key>:<id>`；
/// 已下载页加收藏 / venera 导入 = 裸 id + `custom_js_<key>`（或 `custom_<key>`）
/// 的 type 哈希。只追加，不改顺序：`toDownloadId()` 取 first，必须保持旧值。
void _addJsFavoriteDownloadIds(Set<String> candidates, String target, int type) {
  // 内置源 type（含旧 hash 形态）沿用原有候选，不补 JS 哈希：内置 Komiic（8）
  // 与同名 JS 源（jsKey='Komiic'）撞名时，sourceKeyOf(...,8) 经历史别名表返回
  // 'Komiic'、equivalentTypesOf 也会把 custom_js_Komiic 哈希算进同源集合；不挡会
  // 让内置 Komiic 收藏认领 JS 源下载记录（串源）；'Komiic'.hashCode 等同理。
  if (ComicSourceTypeRegistry.isBuiltinOrLegacyFavoriteType(type)) {
    return;
  }
  final trimmed = target.trim();
  if (trimmed.isEmpty) return;
  // ⓪ 本地收藏写入经 storageTypeOf 把已装 JS 源的 type 归一成裸 jsKey 哈希
  // （真实落库形态，如 'jstest'.hashCode）；sourceKeyOf 认不出这一形态。
  final barePrefixed =
      ComicSourceTypeRegistry.jsPrefixedSourceKeyForBareHash(type);
  if (barePrefixed != null) {
    if (jsSourceRecordFor(barePrefixed) != null) {
      final identity = JsComicIdentity.parseTarget(trimmed);
      if (identity == null || identity.sourceKey == barePrefixed) {
        _addCandidate(candidates,
            JsComicIdentity(barePrefixed, _normalizeJsFavoriteTarget(trimmed))
                .downloadId);
      }
    }
    return;
  }
  final identity = JsComicIdentity.parseTarget(trimmed);
  if (identity != null) {
    final sameSource = identity.sourceKey.hashCode == type ||
        ComicSourceTypeRegistry.equivalentTypesOf(
                SourceTypeDomain.favorite, type)
            .contains(identity.sourceKey.hashCode);
    if (sameSource) _addCandidate(candidates, identity.downloadId);
    return;
  }
  final key = ComicSourceTypeRegistry.sourceKeyOf(
      SourceTypeDomain.favorite, type);
  if (key == null) return;
  final jsKey = jsKeyOfSourceKey(key) ?? key;
  if (jsKey.isEmpty) return;
  final prefixed = jsSourceKeyOf(jsKey);
  if (jsSourceRecordFor(prefixed) == null) return; // 未装/未载入：不猜
  _addCandidate(candidates,
      JsComicIdentity(prefixed, _normalizeJsFavoriteTarget(trimmed)).downloadId);
}

List<String> _buildFavoriteDownloadIdCandidates(String target, int type) {
  final candidates = <String>{};
  final declared = parseDeclarativeReference(target);
  if (declared != null) {
    candidates
        .add(declarativeLocalId(declared.installationId, declared.comicId));
  }
  _addCandidate(candidates, _normalizeJsFavoriteTarget(target));
  _addCandidate(candidates, target);
  // JS 精确下载 id 候选只追加（不早于上面两次 _addCandidate，first 不变）。
  _addJsFavoriteDownloadIds(candidates, target, type);

  // Komiic 的运行期常量是 8，但本应用写入的收藏落库 type 是 `'Komiic'.hashCode`
  // （`fromRow` 不归一，两者按 key 比较不相等），所以这里用来源等价判定而不是
  // `case 8`。Komiic 下载记录的 id 形如 `komiic<id>`（小写前缀、无连字符），
  // 缺这一项时已下载的 Komiic 收藏会被误判为「没有本地下载」。
  if (isSameFavoriteSource(FavoriteType(type), FavoriteType.komiic)) {
    final raw = target.trim();
    final id = raw.toLowerCase().startsWith('komiic')
        ? raw.substring(6).replaceFirst(RegExp(r'^[-_]+'), '').trim()
        : raw;
    if (id.isNotEmpty) {
      _addCandidate(candidates, 'komiic$id');
      _addCandidate(candidates, 'Komiic-$id');
      // 历史/自定义键前缀形态也保留，避免只改了新形态而漏掉旧记录。
      _addCustomFavoriteCandidates(candidates, id, 'Komiic');
    }
    // Komiic 也走写回键（89 §14.17）：上面提前 return 曾跳过尾部追加，
    // 导致 venera 匹配写回的 Komiic 行永远不亮「已下载」。
    _addFavoriteWritebackCandidate(candidates, target, type);
    return candidates.toList();
  }

  switch (type) {
    case 1:
      final ehId = _extractEhGalleryId(target);
      if (ehId != null) {
        _addCandidate(candidates, ehId);
      }
      break;
    case 2:
      _addCandidate(candidates, target.startsWith('jm') ? target : 'jm$target');
      break;
    case 3:
      final hitomiId = _extractHitomiId(target);
      if (target.startsWith('hitomi')) {
        _addCandidate(candidates, target);
      } else if (hitomiId != null) {
        _addCandidate(candidates, 'hitomi$hitomiId');
      }
      break;
    case 4:
      if (target.startsWith('Ht') || target.startsWith('ht')) {
        final suffix = target.substring(2);
        _addCandidate(candidates, 'Ht$suffix');
        _addCandidate(candidates, 'ht$suffix');
      } else {
        _addCandidate(candidates, 'Ht$target');
        _addCandidate(candidates, 'ht$target');
      }
      break;
    case 6:
      _addCandidate(
          candidates, target.startsWith('nhentai') ? target : 'nhentai$target');
      break;
    case 9:
      // Pixiv：下载记录 id 形如 `pixiv{illustId}`（见 PixivReadingData.downloadId），
      // 因此候选里同时放裸 ID 与带前缀形式，兼容历史/收藏 target 只存数字 id 的情况。
      _addCandidate(
          candidates, target.startsWith('pixiv') ? target : 'pixiv$target');
      break;
    default:
      _addCustomFavoriteCandidates(
          candidates,
          target,
          ComicSourceTypeRegistry.sourceKeyOf(
              SourceTypeDomain.favorite, type));
      break;
  }

  // venera 匹配写回后的下载行关联键（89 §14.17）：行 id 是 `venera_<sha1>`，
  // 上面对真实下载 id 形态的候选都命中不了，靠这个键与本地库侧对齐。
  // 放最后追加，不影响 `toDownloadId()` 取 first 的既有语义。
  _addFavoriteWritebackCandidate(candidates, target, type);

  return candidates.toList();
}

/// 追加「venera 匹配写回」关联键；推不出可靠值不追加（宁缺勿错，89 §14.17）。
void _addFavoriteWritebackCandidate(
  Set<String> candidates,
  String target,
  int type,
) {
  final writeback = _favoriteWritebackTarget(target, type);
  if (writeback == null) return;
  _addCandidate(
      candidates, favoriteDownloadWritebackKey(writeback.$1, writeback.$2));
}

final class FavoriteType {
  final int key;

  const FavoriteType(this.key);

  static FavoriteType get picacg => const FavoriteType(0);
  static FavoriteType get ehentai => const FavoriteType(1);
  static FavoriteType get jm => const FavoriteType(2);
  static FavoriteType get hitomi => const FavoriteType(3);
  static FavoriteType get htManga => const FavoriteType(4);
  static FavoriteType get nhentai => const FavoriteType(6);
  static FavoriteType get copyManga => const FavoriteType(7);
  static FavoriteType get komiic => const FavoriteType(8);

  /// 第十八轮新增：Pixiv 本地收藏类型。
  ///
  /// key=9 是紧接 Komiic(8) 之后的下一个空闲值 —— 0~8 已被 picacg/ehentai/jm/
  /// hitomi/htManga/(5 空)/nhentai/copyManga/Komiic 占用，不可复用。
  static FavoriteType get pixiv => const FavoriteType(9);

  /// 显示名：内置源是固定中文/英文名，JS 源是源自己声明的 name，源未装载时退化为
  /// sourceKey（如 `hitomi`）。映射全部由 [ComicSourceTypeRegistry] 提供，收藏与
  /// 历史共用同一套解析规则，不再各写一份只有 4 个源的硬编码表。
  String get name => ComicSourceTypeRegistry.displayNameOf(
      SourceTypeDomain.favorite, key);

  @override
  bool operator ==(Object other) => other is FavoriteType && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

class FavoriteItem {
  String name;
  String author;
  FavoriteType type;
  List<String> tags;
  String target;
  String coverPath;
  String time = getCurTime();

  /// 构造即归一 [coverPath]（[normalizeNhentaiCoverUrl]）。
  ///
  /// 放这里而不是各展示页：venera 导入的旧行仍带着 `cover.webp.webp` /
  /// `//t1.nhentai.net/...`，而收藏封面在「收藏页 / 本地搜索 / 服务端接口 /
  /// 转出」多处读取，逐个调用点补必然漏；在模型入口收口一次即可全链路干净，
  /// 且**不改库**——旧数据下次被重新导入或更新时自然变干净。
  FavoriteItem({
    required this.target,
    required this.name,
    required String coverPath,
    required this.author,
    required this.type,
    required this.tags,
  }) : coverPath = normalizeNhentaiCoverUrl(coverPath);

  factory FavoriteItem.fromDownloadedItem(
    DownloadedItem comic, {
    required String coverPath,
  }) {
    final json = comic.toJson();
    final explicitFavoriteTarget = json['favoriteTarget']?.toString().trim();
    var target =
        explicitFavoriteTarget != null && explicitFavoriteTarget.isNotEmpty
            ? explicitFavoriteTarget
            : comic.id;
    var type = FavoriteType.picacg;
    switch (comic.type) {
      case DownloadType.picacg:
        target =
            explicitFavoriteTarget != null && explicitFavoriteTarget.isNotEmpty
                ? explicitFavoriteTarget
                : _stripLocalDownloadPrefix(comic.id);
        type = FavoriteType.picacg;
        break;
      case DownloadType.ehentai:
        final link = json['link']?.toString().trim();
        target =
            explicitFavoriteTarget != null && explicitFavoriteTarget.isNotEmpty
                ? explicitFavoriteTarget
                : link != null && link.isNotEmpty
                    ? link
                    : _stripLocalDownloadPrefix(comic.id);
        type = FavoriteType.ehentai;
        break;
      case DownloadType.jm:
        target =
            explicitFavoriteTarget != null && explicitFavoriteTarget.isNotEmpty
                ? explicitFavoriteTarget
                : _stripKnownPrefix(_stripLocalDownloadPrefix(comic.id), 'jm');
        type = FavoriteType.jm;
        break;
      case DownloadType.hitomi:
        final link = json['link']?.toString().trim();
        target =
            explicitFavoriteTarget != null && explicitFavoriteTarget.isNotEmpty
                ? explicitFavoriteTarget
                : link != null && link.isNotEmpty
                    ? link
                    : _stripKnownPrefix(
                        _stripLocalDownloadPrefix(comic.id), 'hitomi');
        type = FavoriteType.hitomi;
        break;
      case DownloadType.htmanga:
        target =
            explicitFavoriteTarget != null && explicitFavoriteTarget.isNotEmpty
                ? explicitFavoriteTarget
                : _stripKnownPrefix(_stripLocalDownloadPrefix(comic.id), 'Ht');
        target = _stripKnownPrefix(target, 'ht');
        type = FavoriteType.htManga;
        break;
      case DownloadType.nhentai:
        target = explicitFavoriteTarget != null &&
                explicitFavoriteTarget.isNotEmpty
            ? explicitFavoriteTarget
            : _stripKnownPrefix(_stripLocalDownloadPrefix(comic.id), 'nhentai');
        type = FavoriteType.nhentai;
        break;
      case DownloadType.pixiv:
        // Pixiv 的 illustId 只存在于下载 id 的 `pixiv{id}` 前缀里，
        // 故走 _stripKnownPrefix 去掉前缀，与 jm/nhentai 的既有口径一致。
        target = explicitFavoriteTarget != null &&
                explicitFavoriteTarget.isNotEmpty
            ? explicitFavoriteTarget
            : _stripKnownPrefix(_stripLocalDownloadPrefix(comic.id), 'pixiv');
        type = FavoriteType.pixiv;
        break;
      case DownloadType.copyManga:
        target = _customFavoriteTarget(comic);
        type = FavoriteType.copyManga;
        break;
      case DownloadType.komiic:
        target = _customFavoriteTarget(comic);
        type = FavoriteType.komiic;
        break;
      case DownloadType.other:
      case DownloadType.favorite:
        target = _customFavoriteTarget(comic);
        type = _customFavoriteType(comic);
        break;
    }
    final localReference = localCoverReferenceForItem(comic);
    if (localReference.startsWith('local_work::')) target = localReference;
    return FavoriteItem(
      target: target,
      name: comic.name,
      coverPath: coverPath,
      author: resolveDownloadedAuthors(comic).join(', '),
      type: type,
      tags: comic.tags,
    );
  }

  static String _stripLocalDownloadPrefix(String id) {
    const marker = '::';
    if (!id.startsWith('local_download::')) {
      return id;
    }
    final index = id.lastIndexOf(marker);
    return index == -1 ? id : id.substring(index + marker.length);
  }

  static String _stripKnownPrefix(String value, String prefix) {
    return value.startsWith(prefix) ? value.substring(prefix.length) : value;
  }

  /// 下载条目的「行身份」（sourceKey / comicId / installationId）。
  ///
  /// `CustomDownloadedItem` 直接有这些字段；托管下载的 [LocalLibraryComicItem]
  /// 是包装层——`toJson()` 不含它们，只在 `sourceRowJson`（download.db 的原始
  /// json 列）里带着。**「已下载 → 收藏到本地」拿到的正是包装层**：不还原就会
  /// 让「绅士漫画(JS 源)」的已下载条目收藏成本地收藏后变成 Picacg（旧
  /// `_customFavoriteType` 只判 `comic is CustomDownloadedItem`，包装层命中
  /// 不了 → 落到 0）。venera 导入的写回行同理（`comic.type` 恒 `other`）。
  static ({String sourceKey, String comicId, String installationId})
      _customDownloadedIdentity(DownloadedItem comic) {
    if (comic is CustomDownloadedItem) {
      return (
        sourceKey: comic.sourceKey.trim(),
        comicId: comic.comicId.trim(),
        installationId: (comic.installationId ?? '').trim(),
      );
    }
    final raw = comic.toJson()['sourceRowJson'];
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return (
            sourceKey: decoded['sourceKey']?.toString().trim() ?? '',
            comicId: decoded['comicId']?.toString().trim() ?? '',
            installationId: decoded['installationId']?.toString().trim() ?? '',
          );
        }
      } catch (_) {
        // 坏 JSON：按无身份处理（target 继续走旧的回退推断）。
      }
    }
    return (sourceKey: '', comicId: '', installationId: '');
  }

  static String _customFavoriteTarget(DownloadedItem comic) {
    final identity = _customDownloadedIdentity(comic);
    if (identity.installationId.isNotEmpty) {
      return declarativeReference(identity.installationId, identity.comicId);
    }
    if (identity.comicId.isNotEmpty) return identity.comicId;
    final json = comic.toJson();
    final comicId = json['comicId']?.toString().trim();
    if (comicId != null && comicId.isNotEmpty) {
      return comicId;
    }
    return _stripLocalDownloadPrefix(comic.id);
  }

  static FavoriteType _customFavoriteType(DownloadedItem comic) {
    final sourceKey = _customDownloadedIdentity(comic).sourceKey;
    if (sourceKey.isEmpty) return const FavoriteType(0);
    // 内置来源（venera 写回的 ehentai / nhentai 等）归回内置枚举；
    // JS 源保留 hash 形态（`custom_js_<key>`.hashCode，显示名走来源注册表）。
    final builtin = ComicSourceTypeRegistry.builtinTypeOf(
      SourceTypeDomain.favorite,
      sourceKey,
    );
    if (builtin != null) return FavoriteType(builtin);
    return FavoriteType(sourceKey.hashCode);
  }

  /// Convert favorite target to download DB ID.
  /// The first candidate is the preferred local download ID; callers that need
  /// robust compatibility should use [candidateDownloadIds].
  String toDownloadId() {
    return candidateDownloadIds().first;
  }

  List<String> candidateDownloadIds() =>
      _buildFavoriteDownloadIdCandidates(target, type.key);

  Map<String, dynamic> toJson() => {
        "name": name,
        "author": author,
        "type": type.key,
        "tags": tags,
        "target": target,
        "coverPath": coverPath,
        "time": time
      };

  FavoriteItem.fromJson(Map<String, dynamic> json)
      : name = json["name"],
        author = json["author"],
        type = FavoriteType(json["type"]),
        tags = List<String>.from(json["tags"]),
        target = json["target"],
        coverPath = normalizeNhentaiCoverUrl(json["coverPath"]),
        time = json["time"];

  FavoriteItem.fromRow(Row row)
      : name = row["name"],
        author = row["author"],
        type = FavoriteType(row["type"]),
        tags = (row["tags"] as String).split(","),
        target = row["target"],
        // 旧数据兜底：已入库的行仍是双后缀/协议相对，读出时归一（不改库）。
        coverPath = normalizeNhentaiCoverUrl(row["cover_path"]),
        time = row["time"] {
    tags.remove("");
  }

  @override
  bool operator ==(Object other) {
    return other is FavoriteItem &&
        other.target == target &&
        other.type == type;
  }

  @override
  int get hashCode => target.hashCode ^ type.hashCode;
}

class FavGroup {
  final String name;
  int order;

  FavGroup(this.name, {this.order = 0});

  @override
  bool operator ==(Object other) => other is FavGroup && other.name == name;

  @override
  int get hashCode => name.hashCode;
}

class FavoriteItemWithFolderInfo {
  FavoriteItem comic;
  String folder;

  FavoriteItemWithFolderInfo(this.comic, this.folder);

  @override
  bool operator ==(Object other) {
    return other is FavoriteItemWithFolderInfo &&
        other.comic == comic &&
        other.folder == folder;
  }

  @override
  int get hashCode => comic.hashCode ^ folder.hashCode;
}

class _FolderRecord {
  const _FolderRecord({required this.folderName, required this.tableName});

  final String folderName;
  final String tableName;
}

enum FavoriteFolderCreateTarget {
  current,
  original,
}

enum LocalFavoriteAddStatus { added, alreadyPresent, failed }

/// 按 `(target, type)` 回写收藏条目元数据的三态结果（89 §15 T8）。
///
/// 为什么不能继续用 bool：`updateComicInfoWithoutNotification` 的 false 同时
/// 表示「字段没变化（幂等成功）」与「找不到记录（失败/夹不存在）」；「更新信息」
/// 把后者当成功会谎报，把前者当失败会误报「本地记录未找到」（真机反馈）。
/// 旧 bool API 保持原语义（true = 实际变化）不动，给 venera 匹配写回等调用方；
/// 「更新信息」改用本三态。
enum LocalFavoriteComicInfoUpdateOutcome {
  /// 至少一个字段实际变化并已写库。
  updated,

  /// 记录存在，但待写入的值与库内一致（无变化 = 幂等成功，不是失败）。
  unchanged,

  /// 找不到可更新对象：target / type 为空、夹表不存在或没有匹配记录。
  notFound,
}

class LocalFavoriteRelationResult {
  const LocalFavoriteRelationResult(
      this.folder, this.target, this.type, this.status,
      {this.error});
  final String folder;
  final String target;
  final FavoriteType type;
  final LocalFavoriteAddStatus status;
  final String? error;
  (String, String) get comicIdentity =>
      (target, ComicSourceTypeRegistry.canonicalIdentityOf(
          SourceTypeDomain.favorite, type.key));
}

/// 后台补全单条写回目标：只写 tags（按 `(folder, target, typeKey)` 定位）。
///
/// 2026-12-20（120 §13.6.6）：写库成功后由 `backfillLocalFavoriteDetailTags`
/// 生成，交给 `LocalFavoritesManager.backfillComicTags` 一次性批量回写。
/// 不碰 name / author / cover_path / time / display_order，也不新建记录。
class LocalFavoriteTagUpdate {
  const LocalFavoriteTagUpdate({
    required this.folder,
    required this.target,
    required this.typeKey,
    required this.tags,
  });

  final String folder;
  final String target;

  /// `FavoriteType.key`（与 `updateComicInfoWithoutNotification` 的 `type` 同义）。
  final int typeKey;

  /// 详情全量 tags；空列表会被批量 API 跳过（计 unchanged，不写库）。
  final List<String> tags;
}

/// 批量 tags 回写统计。
///
/// `changed` = 实际写入的条数；`unchanged` = 库中已是同 tags 或记录/夹不存在
/// （`updateComicInfoWithoutNotification` 返回 false，**不是失败**）；
/// `failed` = 单条写库抛异常被隔离的条数。三者相加等于入参 update 数。
class LocalFavoriteTagUpdateReport {
  const LocalFavoriteTagUpdateReport({
    required this.changed,
    required this.unchanged,
    required this.failed,
  });

  final int changed;
  final int unchanged;
  final int failed;

  bool get isEmpty => changed == 0 && unchanged == 0 && failed == 0;
}

class LocalFavoriteBatchResult {
  LocalFavoriteBatchResult(
    Iterable<LocalFavoriteRelationResult> relations, {
    Iterable<String> createdFolders = const [],
    Map<String, String> folderCreationFailures = const {},
    this.removedRelations = 0,
  })  : relations = List.unmodifiable(relations),
        createdFolders = List.unmodifiable(createdFolders),
        folderCreationFailures = Map.unmodifiable(folderCreationFailures);

  final List<LocalFavoriteRelationResult> relations;
  final List<String> createdFolders;
  final Map<String, String> folderCreationFailures;
  final int removedRelations;
  int _count(LocalFavoriteAddStatus status) =>
      relations.where((r) => r.status == status).length;
  int get addedRelations => _count(LocalFavoriteAddStatus.added);
  int get alreadyPresentRelations =>
      _count(LocalFavoriteAddStatus.alreadyPresent);
  int get failedRelations => _count(LocalFavoriteAddStatus.failed);
  int get addedComics => relations
      .where((r) => r.status == LocalFavoriteAddStatus.added)
      .map((r) => r.comicIdentity)
      .toSet()
      .length;
  int get totalComics => relations.map((r) => r.comicIdentity).toSet().length;
  int get completedComics {
    final failed = relations
        .where((r) => r.status == LocalFavoriteAddStatus.failed)
        .map((r) => r.comicIdentity)
        .toSet();
    return totalComics - failed.length;
  }

  int get folderCount => relations.map((r) => r.folder).toSet().length;
  bool get allCompleted =>
      relations.isNotEmpty &&
      failedRelations == 0 &&
      folderCreationFailures.isEmpty;
}

/// 一个已打开的物理收藏库及其在“主库优先”合并里的位置。
///
/// 供 `LocalFavoriteGroupService` 做结构操作使用；不属于界面契约。之所以不直接把
/// `Database` 暴露成公共字段：句柄的生命周期必须由本类独占管理（切换根、dispose
/// 时不能在飞句柄），结构操作只能通过下面的方法间接使用它。
class LocalFavoriteLegacyRoot {
  const LocalFavoriteLegacyRoot({
    required this.path,
    required this.storageRootKey,
    required this.isPrimary,
    required this.index,
  });

  final String path;
  final String storageRootKey;
  final bool isPrimary;

  /// 在 [LocalFavoritesManager.legacyRoots] 里的下标；结构操作按它定位句柄。
  final int index;
}

/// 一个收藏夹在某个物理库里的物理行快照（供复制使用）。
class LocalFavoriteLegacyRow {
  const LocalFavoriteLegacyRow(this.values);

  /// 顺序与 `localFavoriteRowColumns` 一致。
  final List<Object?> values;

  String get target => values[0]?.toString() ?? '';
  String get name => values[1]?.toString() ?? '';
  String get author => values[2]?.toString() ?? '';
  int get type => values[3] is int ? values[3] as int : 0;
  String get tags => values[4]?.toString() ?? '';
  String get coverPath => values[5]?.toString() ?? '';
  String get time => values[6]?.toString() ?? '';
  int get displayOrder => values[7] is int ? values[7] as int : 0;

  /// 与 [ComicSourceTypeRegistry.canonicalIdentityOf] 同口径去重键。
  String get identity => '$target|${ComicSourceTypeRegistry.canonicalIdentityOf(
      SourceTypeDomain.favorite, type)}';
}

/// 本地收藏库的唯一写者。
///
/// ## 串行协调（06 §5.3.5）
///
/// 所有**会写库**的入口都排在同一条串行队列上，并返回“持久完成”Future：结构提交
/// 落盘、统一 emit、封面属主同步完成之后才 complete。不存在同步写旁路；读仍然
/// 直接读已提交状态（同步、只读），因此界面不需要等待全局 IO。
///
/// ## 初始化顺序（06 §5.3.4）
///
/// `init` 分两段：先打开**不改表**的句柄并交给组服务恢复 pending journal，再跑会
/// 迁移表的 `_checkAndCreate` 与默认归属收敛。这样恢复看到的是 prepare 时的证据，
/// 而不是被 schema 修补改写过的现场。
class LocalFavoritesManager {
  factory LocalFavoritesManager() =>
      cache ?? (cache = LocalFavoritesManager._create());

  LocalFavoritesManager._create();

  static LocalFavoritesManager? cache;

  /// 当前**存活**的主库句柄；未打开或已 dispose 时为 null。
  ///
  /// 刻意用可空字段而不是 `late Database`：`dispose()` 之后留下的已关闭句柄如果
  /// 还是非空，`_initInternal` 会把它当成“上一次的活上下文”，从而把
  /// “保留未修表句柄等 retryRecovery”的首次打开误判成需要回滚并抛错（06 §5.3.4）。
  Database? _db;
  Database? _secondaryDb;

  /// 主库文件路径；与 [_db] 同生命周期，dispose 时一起清空。
  String? _dbPath;

  /// 取存活主库句柄；未打开时明确失败，绝不返回已 dispose 的对象。
  Database get _activeDb {
    final database = _db;
    if (database == null) {
      throw const LocalFavoriteGroupUnavailableException('收藏数据源尚未打开');
    }
    return database;
  }

  /// 本次上下文冻结的物理根（主库在前）。切换根必须走组服务的新请求入口。
  final List<String> _rootPaths = <String>[];
  int _contextGeneration = 0;

  final _foldersController = StreamController<List<FavGroup>>.broadcast();
  final _cachedFavoritedTargets = <String, bool>{};
  final _cachedFavoritedComics = <(String, String)>{};
  bool _favoritedTargetsDirty = true;
  int _storageGeneration = 0;
  bool _storageReady = false;
  Future<void>? _ensuringStorage;
  bool _coverOwnersDirty = false;
  Future<void> _coverOwnerSynchronization = Future<void>.value();

  /// 串行队列：结构写入、批量写入、init/dispose 都在同一条链上。
  Future<void> _queueTail = Zone.root.run(() => Future<void>.value());
  int _queueDepth = 0;

  /// 队列是否有在飞/排队操作。根切换入口据此判断“先 settle 还是直接拒绝”。
  bool get hasQueuedWork => _queueDepth > 0;

  /// 本类打开的物理根（主库在前，已规范化成绝对路径）。
  List<String> get rootPaths => List.unmodifiable(_rootPaths);

  int get contextGeneration => _contextGeneration;

  bool get isStorageReady => _storageReady;

  /// 等待当前数据源 lease 后再按需初始化；并发懒读取共享同一个 Future。
  Future<void> ensureReady() {
    final active = _ensuringStorage;
    if (active != null) return active;
    late final Future<void> task;
    task = _ensureReadyAfterLease().whenComplete(() {
      if (identical(_ensuringStorage, task)) _ensuringStorage = null;
    });
    return _ensuringStorage = task;
  }

  Future<void> _ensureReadyAfterLease() async {
    await LocalFavoriteGroupService.instance.waitForContextLease();
    if (_storageReady) return;
    await init();
  }

  /// 句柄是否已打开（schema 修补前后的**恢复**都用它判断可用性）。
  ///
  /// 与 [isStorageReady] 的区别：`isStorageReady` 只在 schema 修补、旧 JSON 迁移与
  /// 默认归属收敛全部完成后才为 true；恢复必须在它之前就能读表，所以单独暴露。
  ///
  /// 判据是**句柄本身是否存活**，不是“根清单非空”：dispose 会同时清空两者，但仍
  /// 要求这里能独立区分“字段残留”与“真的打开”，否则已关闭句柄会被当成活上下文。
  bool get hasOpenHandles => _db != null;

  int get storageGeneration => _storageGeneration;

  /// 按根下标执行 legacy 结构写；供组服务在同一队列内调用。
  List<LocalFavoriteLegacyRoot> get legacyRoots => [
        for (var index = 0; index < _rootPaths.length; index++)
          LocalFavoriteLegacyRoot(
            path: _rootPaths[index],
            storageRootKey: favoriteGroupStorageRootKey(_rootPaths[index]),
            isPrimary: index == 0,
            index: index,
          ),
      ];

  /// 本次会话真正打开的legacy句柄。副库文件不存在时保留其配置根身份，
  /// 但不把它暴露为可执行物理操作的句柄。
  List<LocalFavoriteLegacyRoot> get openedLegacyRoots => [
        for (final root in legacyRoots)
          if (root.index == 0 || _secondaryDb != null) root,
      ];

  Database _legacyDbAt(int index) {
    if (index == 0) return _activeDb;
    final secondary = _secondaryDb;
    if (secondary == null) {
      throw StateError('收藏数据源的副库当前不可用');
    }
    return secondary;
  }

  /// 在**单个事务**里执行一段 legacy 写；失败回滚并原样抛出。
  ///
  /// 事务内不允许 `await`：SQLite 的单连接事务不能被事件循环打断，否则别的排队
  /// 操作会看到半提交的表。需要等待的分段由调用方拆到事务之外。
  T inLegacyTransaction<T>(int rootIndex, T Function(Database db) action) {
    final db = _legacyDbAt(rootIndex);
    db.execute('BEGIN IMMEDIATE');
    try {
      final result = action(db);
      db.execute('COMMIT');
      return result;
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
      rethrow;
    }
  }

  /// 把 [action] 排进串行队列。
  ///
  /// 队列本身运行在 `Zone.root`，页面销毁不会取消已排队的持久操作；错误仍抛回
  /// 调用方 Zone。**这是唯一的结构写入入口**，不要在队列外直接写库。
  Future<T> runExclusive<T>(Future<T> Function() action) {
    _queueDepth++;
    final result = Completer<T>();
    Zone.root.run(() {
      _queueTail = _queueTail.then((_) async {
        try {
          result.complete(await action());
        } catch (error, stack) {
          result.completeError(error, stack);
        } finally {
          _queueDepth--;
        }
      });
    });
    return result.future;
  }

  /// 等队列里已排队的操作全部结束（不含之后新排队的操作）。
  Future<void> settleQueue() {
    final snapshot = _queueTail;
    return snapshot;
  }

  void _synchronizeCoverOwners() {
    if (_storageReady && _coverOwnersDirty) {
      _coverOwnerSynchronization = synchronizeFavoriteCoverOwners(_dbs);
      _coverOwnersDirty = false;
      unawaited(_coverOwnerSynchronization);
    }
  }

  /// 结构操作版的属主同步：**等**账本发布完成再返回（06 §5.3.11）。
  Future<void> synchronizeCoverOwnersNow() async {
    _coverOwnersDirty = false;
    final generation = _storageGeneration;
    final snapshot = synchronizeFavoriteCoverOwners(_dbs);
    _coverOwnerSynchronization = snapshot;
    await snapshot;
    // 同步期间若又发生写，保留 dirty 让下一次 emit 再补一遍。
    if (generation != _storageGeneration) {
      _coverOwnersDirty = true;
    }
  }

  /// 打开两库并完成初始化。见类文档的两段顺序说明。
  ///
  /// [dataRoots] 允许测试注入隔离目录；正常调用使用配置的受管根。
  ///
  /// 根切换冻结期间，**外部** init/dispose 必须先排队等租约结束：否则会在旧根
  /// settle 到一半时把句柄换成新根，恢复去看的现场就不是 prepare 时的那一个
  /// （06 §5.3.9）。租约自己的重开走 `isLifecycleAuthorized` 不受此限。
  Future<void> init({List<String>? dataRoots}) async {
    await _awaitRootSwitchLeaseOrAuthorized();
    // init 自己就是队首动作；[_initInternal] 不再排队，避免自我死锁。
    return runExclusive(() async {
      // 批量收藏可能在让出事件循环后切库；先保存旧句柄已经提交的关系。
      _synchronizeCoverOwners();
      _storageGeneration++;
      await _initInternal(dataRoots);
    });
  }

  /// 冻结窗口内的外部生命周期调用必须先等到解冻。
  Future<void> _awaitRootSwitchLeaseOrAuthorized() async {
    final service = LocalFavoriteGroupService.instance;
    if (!service.isRootSwitchFrozen || service.isLifecycleAuthorized) return;
    await service.waitForContextLease();
  }

  Future<void> _initInternal(List<String>? dataRoots) async {
    final requestedRoots = dataRoots ?? await getManagedDataRoots();
    if (requestedRoots.isEmpty) {
      throw StateError('没有可用的收藏数据源根目录');
    }
    final requested = [
      for (final root in requestedRoots) Directory(root).absolute.path,
    ];
    var roots = requested;
    try {
      final recoveryRoots = await LocalFavoriteGroupService.instance
          .indexedRecoveryRootsForManagerInitialization();
      if (recoveryRoots != null) {
        roots = [
          for (final root in recoveryRoots) Directory(root).absolute.path
        ];
      }
    } catch (_) {
      // service 会保留索引错误；稍后 pre-schema 门禁将阻止任何 schema repair。
    }
    if (roots.isEmpty) {
      throw StateError('没有可用的收藏恢复根目录');
    }

    // 上一次的**存活**上下文（dispose 后为 null）。判据就是句柄本身：已关闭的
    // 句柄绝不能被当成“上次还开着”，否则首次打开会走回滚分支并抛错。
    final previousDb = _db;
    final previousSecondaryDb = _secondaryDb;
    final previousRoots = List<String>.of(_rootPaths);
    final previousDbPath = _dbPath;
    final previousContextGeneration = _contextGeneration;
    final previousStorageReady = _storageReady;
    final previousFavoritedTargetsDirty = _favoritedTargetsDirty;
    final previousCoverOwnersDirty = _coverOwnersDirty;
    final previousTargets = Map<String, bool>.of(_cachedFavoritedTargets);
    final previousComics = Set<(String, String)>.of(_cachedFavoritedComics);

    final primaryPath = managedDataFilePath(roots.first, 'local_favorite.db');
    Database? nextDb;
    Database? nextSecondaryDb;
    try {
      File(primaryPath).parent.createSync(recursive: true);
      nextDb = sqlite3.open(primaryPath);
      if (roots.length > 1) {
        final secondaryPath =
            managedDataFilePath(roots[1], 'local_favorite.db');
        if (File(secondaryPath).existsSync()) {
          nextSecondaryDb = sqlite3.open(secondaryPath);
        }
      }
    } catch (_) {
      try {
        nextSecondaryDb?.dispose();
      } catch (_) {}
      try {
        nextDb?.dispose();
      } catch (_) {}
      rethrow;
    }

    void restorePreviousState() {
      if (previousDb != null) {
        _db = previousDb;
        _secondaryDb = previousSecondaryDb;
        _dbPath = previousDbPath;
        _rootPaths
          ..clear()
          ..addAll(previousRoots);
        _contextGeneration = previousContextGeneration;
        _storageReady = previousStorageReady;
        _favoritedTargetsDirty = previousFavoritedTargetsDirty;
        _coverOwnersDirty = previousCoverOwnersDirty;
        _cachedFavoritedTargets
          ..clear()
          ..addAll(previousTargets);
        _cachedFavoritedComics
          ..clear()
          ..addAll(previousComics);
      } else {
        // 之前没有存活句柄：必须把本次尝试的句柄字段一起清空。否则调用方随后
        // dispose 掉 nextDb 时，`_db` 会留下一个**已关闭**的非空句柄，下一次 init
        // 又会把它当活上下文（正是 B 要根治的错位）。
        _db = null;
        _dbPath = null;
        _rootPaths.clear();
        _secondaryDb = null;
        _storageReady = false;
        _contextGeneration = previousContextGeneration;
      }
    }

    _storageReady = false;
    _favoritedTargetsDirty = true;
    _cachedFavoritedTargets.clear();
    _cachedFavoritedComics.clear();
    _rootPaths
      ..clear()
      ..addAll(roots);
    _contextGeneration++;
    _dbPath = primaryPath;
    _db = nextDb;
    _secondaryDb = nextSecondaryDb;

    try {
      // 恢复 journal 必须先于任何 legacy schema repair。
      try {
        await LocalFavoriteGroupService.instance
            .prepareForManagerInitialization(this);
      } catch (_) {
        // 下面的明确门禁决定是否可继续；不能吞掉后照常修表。
      }
      if (!LocalFavoriteGroupService.instance.canRepairLegacySchema) {
        if (previousDb != null) {
          // 已有存活上下文且恢复未完成：回滚到上一份上下文并明确失败（下面的
          // catch 负责实际回滚与关闭本次新句柄，这里只决定“要不要报错”）。
          throw LocalFavoriteGroupUnavailableException(
            LocalFavoriteGroupService.instance.restrictionReason ??
                '收藏恢复未完成，已阻止 schema repair',
            opId: LocalFavoriteGroupService.instance.restrictionOperationId,
          );
        }
        // 首次打开时保留不改表的句柄，供显式 retryRecovery 继续使用。
        return;
      }

      _checkAndCreate(_activeDb);
      final secondary = _secondaryDb;
      if (secondary != null) _checkAndCreate(secondary);
      await readData();
      _storageReady = true;
      _coverOwnersDirty = true;
      try {
        await LocalFavoriteGroupService.instance
            .completeManagerInitialization(this);
      } catch (_) {
        // 收藏可读与分组可用分开；服务保留受限状态。
      }
      if (!LocalFavoriteGroupService.instance.shouldDeferManagerPublication) {
        _emitFolders();
        await _coverOwnerSynchronization;
      }
    } catch (_) {
      restorePreviousState();
      // 本次新开的句柄一律关闭：失败路径上既不留在字段里（可能是已 dispose 的
      // 句柄），也不泄漏；`previousDb` 若为同一个对象则保持不动。
      if (!identical(previousDb, nextDb)) {
        try {
          nextSecondaryDb?.dispose();
        } catch (_) {}
        try {
          // 此处 nextDb 必然非空：打开阶段的 catch 已经 rethrow，流程能走到这里
          // 说明上面对 nextDb 的赋值成功。
          nextDb.dispose();
        } catch (_) {}
      }
      rethrow;
    }

    if (!identical(previousDb, nextDb)) {
      try {
        previousDb?.dispose();
      } catch (_) {}
    }
    if (!identical(previousSecondaryDb, nextSecondaryDb)) {
      try {
        previousSecondaryDb?.dispose();
      } catch (_) {}
    }
    if (!_sameRoots(previousRoots, _rootPaths) &&
        !LocalFavoriteGroupService.instance.shouldDeferManagerPublication) {
      LocalFavoriteGroupService.instance.onManagerRootsChanged(this);
    }
    if (!_sameRoots(roots, requested) && _storageReady) {
      // 按旧 context 恢复完成后，再打开本次调用真正请求的 ambient roots。
      await _initInternal(requested);
    }
  }

  static bool _sameRoots(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (favoriteGroupStorageRootKey(a[i]) !=
          favoriteGroupStorageRootKey(b[i])) {
        return false;
      }
    }
    return true;
  }

  /// 关闭句柄。先等队列排空，绝不在飞事务上 dispose（06 §5.3.9）。
  ///
  /// 根切换冻结期间同样要等租约结束：在 settle 到一半时关掉句柄，恢复读到的
  /// 就不是 prepare 的现场。
  Future<void> dispose() async {
    await _awaitRootSwitchLeaseOrAuthorized();
    return runExclusive(() async {
      _synchronizeCoverOwners();
      _storageGeneration++;
      _storageReady = false;
      _favoritedTargetsDirty = true;
      _cachedFavoritedTargets.clear();
      _cachedFavoritedComics.clear();
      // 先摘字段再关句柄：任何并发读最坏看到“尚未打开”，绝不会拿到已 dispose 的
      // 对象。句柄字段留空是 [hasOpenHandles] 与 init 判据的唯一真相来源。
      final closingDb = _db;
      final closingSecondary = _secondaryDb;
      _db = null;
      _dbPath = null;
      _secondaryDb = null;
      _rootPaths.clear();
      try {
        closingDb?.dispose();
      } catch (_) {}
      try {
        closingSecondary?.dispose();
      } catch (_) {}
      await LocalFavoriteGroupService.instance.onManagerDisposed(this);
    });
  }

  // ---------------------------------------------------------------------------
  // 供 LocalFavoriteGroupService 使用的 legacy 结构原语
  //
  // 这些方法**不做** journal 协调、不发 UI 事件、不碰组库：调用方（组服务）已经在
  // 串行队列里，并负责 prepare/逐库提交/统一 emit。它们只保证“一个物理库一次
  // 事务”，且失败原样抛出。
  // ---------------------------------------------------------------------------

  /// 该根当前实际存在的夹名（不含保留表）。
  List<String> legacyFolderNamesAt(int rootIndex) => [
        for (final record in _getFolderRecords(_legacyDbAt(rootIndex)))
          record.folderName
      ];

  /// 查询已有夹和恢复证据时必须匹配原名，不能把不同大小写的名称当成同一条记录。
  bool legacyHasFolderAt(int rootIndex, String folderName) =>
      _folderExistsInDb(folderName, _legacyDbAt(rootIndex));

  /// 建表前按 SQLite 标识符规则检查目标库，避免已知名称冲突留下待恢复操作。
  bool legacyTableNameTakenAt(int rootIndex, String name) =>
      _legacyDbAt(rootIndex).select(
        "SELECT 1 FROM sqlite_master WHERE type IN ('table','view','index') "
        'AND name = ? COLLATE NOCASE LIMIT 1',
        [name],
      ).isNotEmpty;

  /// 某夹在该根上的物理行数与摘要（供 prepared 证据）。
  List<LocalFavoriteLegacyRow> legacyRowsAt(int rootIndex, String folderName) {
    final db = _legacyDbAt(rootIndex);
    final tableName = _folderTableNameInDb(folderName, db);
    if (tableName == null) return const [];
    final rows = db.select(
      'select * from "$tableName" order by display_order, rowid',
    );
    return [
      for (final row in rows) LocalFavoriteLegacyRow(_legacyRowValues(row))
    ];
  }

  /// 新建夹表（单库事务）。已存在同名表时抛错，绝不覆盖。
  void legacyCreateFolderAt(int rootIndex, String folderName) {
    final db = _legacyDbAt(rootIndex);
    if (_folderExistsInDb(folderName, db)) {
      throw const LocalFavoriteGroupNameConflictException('收藏夹已存在');
    }
    inLegacyTransaction(rootIndex, (db) {
      _createFolderTable(db, folderName);
    });
  }

  /// 重命名夹表（单库事务）：表、`folder_sync`、`folder_order` 一起改。
  void legacyRenameFolderAt(int rootIndex, String oldName, String newName) {
    final db = _legacyDbAt(rootIndex);
    final tableName = _folderTableNameInDb(oldName, db);
    if (tableName == null) return;
    if (_folderExistsInDb(newName, db)) {
      throw const LocalFavoriteGroupNameConflictException('目标收藏夹名已存在');
    }
    inLegacyTransaction(rootIndex, (db) {
      db.execute('ALTER TABLE "$tableName" RENAME TO "$newName";');
      final syncRows = db.select(
          'select 1 from folder_sync where folder_name == ? limit 1',
          [oldName]);
      if (syncRows.isNotEmpty) {
        db.execute(
            'update folder_sync set folder_name = ? where folder_name == ?',
            [newName, oldName]);
      }
      final orderRows = db.select(
          'select order_value from folder_order where folder_name == ?',
          [oldName]);
      if (orderRows.isNotEmpty) {
        final order = orderRows.first['order_value'];
        db.execute(
            'delete from folder_order where folder_name == ?', [oldName]);
        db.execute(
            'insert or replace into folder_order (folder_name, order_value) '
            'values (?, ?)',
            [newName, order]);
      }
    });
    _coverOwnersDirty = true;
  }

  /// 语义删除：整表 drop + 清 `folder_order`（单库事务）。
  ///
  /// 这是**语义删除**专用入口；漫画排序重建用 [_rebuildFolderTableAt]，两者不能
  /// 混用（06 §5.3.8）。
  void legacyDropFolderAt(int rootIndex, String folderName) {
    final db = _legacyDbAt(rootIndex);
    final tableName = _folderTableNameInDb(folderName, db);
    if (tableName == null) return;
    inLegacyTransaction(rootIndex, (db) {
      db.execute('drop table if exists "$tableName";');
      db.execute(
          'delete from folder_order where folder_name == ?', [folderName]);
    });
    _coverOwnersDirty = true;
  }

  /// 用给定行整体重建夹表（单库事务）。
  ///
  /// 用于漫画 **reorder** 与复制写入：先 drop 再按新顺序插入，全部在一个事务里。
  /// 它**不删组归属**——`reorder` 不是语义删除（06 §5.3.8）。
  void legacyReplaceFolderRowsAt(
    int rootIndex,
    String folderName,
    List<List<Object?>> rows,
  ) {
    inLegacyTransaction(rootIndex, (db) {
      final existing = _folderTableNameInDb(folderName, db);
      if (existing != null) {
        db.execute('drop table "$existing";');
      }
      _createFolderTable(db, folderName);
      final tableName = _folderTableNameInDb(folderName, db) ?? folderName;
      final statement = db.prepare(
        'insert into "$tableName" '
        '(target, name, author, type, tags, cover_path, time, display_order) '
        'values (?, ?, ?, ?, ?, ?, ?, ?)',
      );
      try {
        for (final row in rows) {
          statement.execute(row);
        }
      } finally {
        statement.dispose();
      }
    });
    _coverOwnersDirty = true;
  }

  /// 在保持夹表存在的前提下，把一批行插入（复制用；单库事务）。
  void legacyInsertFolderRowsAt(
    int rootIndex,
    String folderName,
    List<List<Object?>> rows,
  ) {
    inLegacyTransaction(rootIndex, (db) {
      final tableName = _folderTableNameInDb(folderName, db);
      if (tableName == null) {
        throw const LocalFavoriteGroupNotFoundException('目标收藏夹不存在');
      }
      final statement = db.prepare(
        'insert or replace into "$tableName" '
        '(target, name, author, type, tags, cover_path, time, display_order) '
        'values (?, ?, ?, ?, ?, ?, ?, ?)',
      );
      try {
        for (final row in rows) {
          statement.execute(row);
        }
      } finally {
        statement.dispose();
      }
    });
    _coverOwnersDirty = true;
  }

  /// 清空某根上的全部收藏夹（用户语义的“清空收藏”）。
  void legacyClearAllFoldersAt(int rootIndex) {
    final db = _legacyDbAt(rootIndex);
    final tables = _getUserTables(db);
    inLegacyTransaction(rootIndex, (db) {
      for (final table in tables) {
        db.execute('drop table if exists "$table";');
      }
      db.execute('drop table if exists folder_order;');
    });
    _coverOwnersDirty = true;
    _favoritedTargetsDirty = true;
  }

  List<Object?> _legacyRowValues(Row row) {
    Object? read(String column) {
      try {
        return row[column];
      } catch (_) {
        return null;
      }
    }

    int readInt(String column) {
      final value = read(column);
      if (value is int) return value;
      if (value is num) return value.toInt();
      return int.tryParse(value?.toString() ?? '') ?? 0;
    }

    return <Object?>[
      read('target')?.toString() ?? '',
      read('name')?.toString() ?? '',
      read('author')?.toString() ?? '',
      readInt('type'),
      read('tags')?.toString() ?? '',
      read('cover_path')?.toString() ?? '',
      read('time')?.toString() ?? '',
      readInt('display_order'),
    ];
  }

  /// 语义清空后的重新打开：仅在队列内、且已确认无 pending 时调用。
  Future<void> reopenAfterClearAll() async {
    _storageReady = false;
    final closingDb = _db;
    final closingPath = _dbPath;
    _db = null;
    _dbPath = null;
    _secondaryDb?.dispose();
    _secondaryDb = null;
    try {
      closingDb?.dispose();
    } catch (_) {}
    if (closingPath != null) {
      final file = File(closingPath);
      if (file.existsSync()) file.deleteSync();
    }
    await _initInternal(List<String>.of(_rootPaths));
  }

  /// 供组服务判断某个夹当前写在哪一个物理库（主库优先）。
  int writeRootIndexFor(String folderName) {
    if (_db != null && _folderExistsInDb(folderName, _activeDb)) return 0;
    final secondary = _secondaryDb;
    if (secondary != null && _folderExistsInDb(folderName, secondary)) return 1;
    return 0;
  }

  /// 主库优先的夹列表（跨两库同名合并）。
  List<String> get visibleFolderNames => _getFolderNameStrings();
}

/// 组服务里用到的、与 legacy 行值同序的列名（复制/镜像时共用）。
const List<String> localFavoriteLegacyRowColumns = <String>[
  'target',
  'name',
  'author',
  'type',
  'tags',
  'cover_path',
  'time',
  'display_order',
];
