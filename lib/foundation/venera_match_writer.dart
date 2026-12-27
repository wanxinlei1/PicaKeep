// venera 匹配成功后的两条写回落点（89 §14.4.5 / §14.6 T7.1）。
//
// A. 暂存库 `download` 行 json —— **白名单语义：存在覆盖、不存在新增**。
//    只动约定键（sourceKey / comicId / sourceName / cover / tags / uploader /
//    subTitle / pageCount），绝不改 `name`（目录名）、`id`、`title` 列、`directory`、
//    `time`、`size`、`downloadedEps`、`chapters`：改目录名会破坏目录对应与已下载页
//    显示（venera_import_staging.dart 的 json 与 download 表都靠它）。
//    写回走 `UPDATE download SET json = ? WHERE id = ?`，不整行重插。
//
// B. 本地收藏夹条目的 4 个字段（name / author / tags / coverPath）——仅当条目带
//    「收藏夹线索」（favorite_folder / favorite_target / favorite_type）时。
//    写前先按 (target, type) 判存在；`updateComicInfo` 的 false 在**已确认存在**后
//    视为 unchanged（无变化是幂等成功，不是失败）。missing / failed 不阻塞 matched。
//
// 回放（重导后把 matched_meta_json 快照写回 download 行）复用同一个写回器：
// `veneraMatchWritebackForReplay(entry)` 从 matched 行重建写回参数（§14.13 M1：
// 必须一并写回 sourceKey 与 comicId），`writeDownload` 是**同步**的，便于同步
// 事务（venera_match_sync.dart）在同一个 BEGIN IMMEDIATE 里执行回放。

import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/comic_source/js_source/lookup.dart'
    show jsKeyOfSourceKey;
import 'package:picakeep/foundation/comic_source_type_registry.dart'
    show ComicSourceTypeRegistry, SourceTypeDomain;
// 注意不能带 `show` 子句：`getAllComics` / `updateComicInfo` 是同一库 part 里的
// 扩展方法（`LocalFavoritesManagerQuery` / `LocalFavoritesManagerComics`），
// `show` 只按名字暴露成员会把扩展过滤掉。
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_update.dart'
    show sanitizeFavoriteTags;
import 'package:picakeep/foundation/online_comic_detail.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/venera_import_staging.dart'
    show ensureVeneraStagingSqliteLibrary, veneraStagingPixivMergeBlocked;
import 'package:picakeep/foundation/venera_match_store.dart';

/// 一次 `download` 行写回的结果。
class VeneraMatchDownloadWriteResult {
  /// 是否写回成功。
  final bool ok;

  /// 失败原因（成功为 null）。
  final String? errorMessage;

  /// 失败是否值得重试（IO / 锁类失败 → 可重试；找不到记录 / 格式不认识 → 不重试）。
  final bool retryable;

  const VeneraMatchDownloadWriteResult._({
    required this.ok,
    this.errorMessage,
    this.retryable = false,
  });

  const VeneraMatchDownloadWriteResult.success()
      : this._(ok: true);

  const VeneraMatchDownloadWriteResult.failure(
    String message, {
    bool retryable = false,
  }) : this._(ok: false, errorMessage: message, retryable: retryable);
}

/// 收藏夹条目查询函数（测试可注入假实现）；默认读 `LocalFavoritesManager`。
typedef VeneraFavoriteLookup = Future<List<FavoriteItem>> Function(
  String folder,
);

/// 收藏夹条目更新函数（测试可注入假实现）；默认走 `LocalFavoritesManager.updateComicInfo`。
///
/// 返回 `false` 在「条目已确认存在」的前提下表示无变化（unchanged），不是失败。
typedef VeneraFavoriteUpdater = Future<bool> Function({
  required String folder,
  required String target,
  required int typeKey,
  String? name,
  String? author,
  List<String>? tags,
  String? coverPath,
});

/// 默认收藏夹查询：`LocalFavoritesManager().getAllComics(folder)`。
Future<List<FavoriteItem>> _defaultFavoriteLookup(String folder) async {
  return LocalFavoritesManager().getAllComics(folder);
}

/// 默认收藏夹更新：`LocalFavoritesManager().updateComicInfo(...)`。
Future<bool> _defaultFavoriteUpdater({
  required String folder,
  required String target,
  required int typeKey,
  String? name,
  String? author,
  List<String>? tags,
  String? coverPath,
}) {
  return LocalFavoritesManager().updateComicInfo(
    folder,
    target,
    typeKey,
    name: name,
    author: author,
    tags: tags,
    coverPath: coverPath,
  );
}

/// 匹配结果写回器（download 行 json + 收藏夹 4 字段）。
class VeneraMatchWriter {
  VeneraMatchWriter({
    VeneraFavoriteLookup? favoriteLookup,
    VeneraFavoriteUpdater? favoriteUpdater,
    this.downloadWriteAttempts = 2,
  })  : _favoriteLookup = favoriteLookup ?? _defaultFavoriteLookup,
        _favoriteUpdater = favoriteUpdater ?? _defaultFavoriteUpdater,
        assert(downloadWriteAttempts >= 1, '至少尝试 1 次');

  final VeneraFavoriteLookup _favoriteLookup;
  final VeneraFavoriteUpdater _favoriteUpdater;

  /// 写 download 行遇到 IO / 锁类失败时的总尝试次数（含首次）。
  final int downloadWriteAttempts;

  /// 写回暂存库 `download` 行 json（白名单语义；同步执行）。
  ///
  /// 失败不抛：返回 [VeneraMatchDownloadWriteResult]。行不存在 / json 形态不认识
  /// 不重试；IO / 锁类失败最多尝试 [downloadWriteAttempts] 次。
  VeneraMatchDownloadWriteResult writeDownload({
    required String rootPath,
    required String entryId,
    required VeneraMatchDownloadWriteback writeback,
  }) {
    if (veneraStagingPixivMergeBlocked(rootPath)) {
      return const VeneraMatchDownloadWriteResult.failure(
          'Pixiv 库正在合并，暂不能写回相关下载记录');
    }
    VeneraMatchDownloadWriteResult last = const VeneraMatchDownloadWriteResult.failure(
      '写回下载记录失败',
      retryable: true,
    );
    for (var attempt = 0; attempt < downloadWriteAttempts; attempt++) {
      last = _writeDownloadOnce(
        rootPath: rootPath,
        entryId: entryId,
        writeback: writeback,
      );
      if (last.ok) return last;
      if (!last.retryable) return last;
    }
    return last;
  }

  VeneraMatchDownloadWriteResult _writeDownloadOnce({
    required String rootPath,
    required String entryId,
    required VeneraMatchDownloadWriteback writeback,
  }) {
    final root = rootPath.trim();
    final id = entryId.trim();
    final sourceKey = writeback.sourceKey.trim();
    if (root.isEmpty) {
      return const VeneraMatchDownloadWriteResult.failure('下载目录为空');
    }
    if (id.isEmpty) {
      return const VeneraMatchDownloadWriteResult.failure('下载记录 id 为空');
    }
    if (sourceKey.isEmpty) {
      return const VeneraMatchDownloadWriteResult.failure('缺少来源');
    }

    ensureVeneraStagingSqliteLibrary();
    Database? db;
    try {
      db = PixivLibrary.openDownloads(root);
      final rows = db.select(
        'SELECT json FROM download WHERE id = ? LIMIT 1',
        <Object?>[id],
      );
      if (rows.isEmpty) {
        return const VeneraMatchDownloadWriteResult.failure('找不到对应的下载记录');
      }
      final rawJson = (rows.first['json'] ?? '').toString();
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) {
        return const VeneraMatchDownloadWriteResult.failure('下载记录格式无法识别');
      }
      final next = _applyWhitelist(
        Map<String, Object?>.from(decoded),
        writeback,
      );
      db.execute(
        'UPDATE download SET json = ? WHERE id = ?',
        <Object?>[jsonEncode(next), id],
      );
      return const VeneraMatchDownloadWriteResult.success();
    } catch (error) {
      // 写失败（IO / 忙 / 锁 / 解析异常）按可重试上报，由调用方决定是否再来。
      return VeneraMatchDownloadWriteResult.failure(
        '写回下载记录失败：$error',
        retryable: true,
      );
    } finally {
      db?.dispose();
    }
  }

  /// 按白名单把 [writeback] 的字段套到现有 json 上：存在覆盖、不存在新增。
  ///
  /// 空值（null / 空串 / sanitize 后空 tags）一律不写——保留原值。
  static Map<String, Object?> _applyWhitelist(
    Map<String, Object?> current,
    VeneraMatchDownloadWriteback writeback,
  ) {
    final next = Map<String, Object?>.from(current);

    final sourceKey = writeback.sourceKey.trim();
    if (sourceKey.isNotEmpty) next['sourceKey'] = sourceKey;

    final comicId = writeback.comicId.trim();
    if (comicId.isNotEmpty) next['comicId'] = comicId;

    final sourceName = _cleanText(writeback.sourceName);
    if (sourceName != null) next['sourceName'] = sourceName;

    final cover = _cleanText(writeback.cover);
    if (cover != null) next['cover'] = cover;

    final tags = sanitizeFavoriteTags(writeback.tags);
    if (tags.isNotEmpty) next['tags'] = tags;

    final uploader = _cleanText(writeback.uploader);
    if (uploader != null) next['uploader'] = uploader;

    final subTitle = _cleanText(writeback.subTitle);
    if (subTitle != null) next['subTitle'] = subTitle;

    if (writeback.pageCount != null) next['pageCount'] = writeback.pageCount;

    return next;
  }

  /// 写回本地收藏夹条目的 4 个字段（仅当三件线索齐全时）。
  ///
  /// 判定顺序：
  /// - 线索不全（夹名 / target / type 任一缺失）→ `skipped`（只补了下载记录）；
  /// - 夹内找不到 `(target, type 等价集合)` → `missing`（不算失败）；
  /// - 找到后 `updateComicInfo` 返回 true → `updated`；false → `unchanged`
  ///   （已确认存在，false 只表示没变化，是幂等成功）；
  /// - 查询或写入抛异常 → `failed`（不阻塞 matched）。
  Future<VeneraFavoriteWriteState> writeFavorite({
    required String folder,
    required String target,
    required int typeKey,
    String? name,
    String? author,
    List<String> tags = const <String>[],
    String? coverPath,
  }) async {
    final folderName = folder.trim();
    final targetId = target.trim();
    if (folderName.isEmpty || targetId.isEmpty) {
      return VeneraFavoriteWriteState.skipped;
    }

    final List<FavoriteItem> comics;
    try {
      comics = await _favoriteLookup(folderName);
    } catch (_) {
      return VeneraFavoriteWriteState.failed;
    }

    // 与 updateComicInfoWithoutNotification 的 `type in (_equivalentTypeList)`
    // 同口径：等价类型集合里任一命中都算同一条收藏。
    final equivalentTypes =
        ComicSourceTypeRegistry.equivalentTypesOf(SourceTypeDomain.favorite, typeKey);
    final matchedTypes = equivalentTypes.isEmpty ? <int>{typeKey} : equivalentTypes;
    FavoriteItem? existing;
    for (final item in comics) {
      if (item.target != targetId) continue;
      if (!matchedTypes.contains(item.type.key)) continue;
      existing = item;
      break;
    }
    if (existing == null) return VeneraFavoriteWriteState.missing;

    final nextName = _cleanText(name);
    final nextAuthor = _cleanText(author);
    final cleanedTags = sanitizeFavoriteTags(tags);
    final nextTags = cleanedTags.isEmpty ? null : cleanedTags;
    final nextCover = _cleanText(coverPath);

    try {
      final changed = await _favoriteUpdater(
        folder: folderName,
        target: targetId,
        typeKey: typeKey,
        name: nextName,
        author: nextAuthor,
        tags: nextTags,
        coverPath: nextCover,
      );
      return changed
          ? VeneraFavoriteWriteState.updated
          : VeneraFavoriteWriteState.unchanged;
    } catch (_) {
      return VeneraFavoriteWriteState.failed;
    }
  }

  /// 按匹配行的收藏夹线索 + 详情写回收藏夹（无线索 → skipped）。
  Future<VeneraFavoriteWriteState> writeFavoriteForEntry({
    required VeneraMatchEntry entry,
    required OnlineComicDetail detail,
  }) {
    if (!entry.hasFavoriteClue) {
      return Future<VeneraFavoriteWriteState>.value(
        VeneraFavoriteWriteState.skipped,
      );
    }
    return writeFavorite(
      folder: entry.favoriteFolder!,
      target: entry.favoriteTarget!,
      typeKey: entry.favoriteType!,
      name: detail.title,
      author: detail.author,
      tags: detail.tags,
      coverPath: detail.coverUrl,
    );
  }
}

/// 统一详情口径的 sourceKey → 下载记录口径（§14.9-4 推荐默认：写旧口径）。
///
/// - 内置源：小写常量原样；
/// - JS 源 `custom_js_<key>` → `custom_<key>`（与导入覆盖档写入 download 的
///   `VeneraTypeMapping.sourceKey` 一致，不改 `CustomDownloadedItem.sourceKey`
///   的既有消费行为）；
/// - 其它：trim 后小写原样（调用方保证不会是空的未知串）。
String veneraDownloadSourceKeyForDetailSource(String detailSourceKey) {
  final key = detailSourceKey.trim();
  if (key.isEmpty) return '';
  final jsKey = jsKeyOfSourceKey(key);
  if (jsKey != null) return 'custom_$jsKey';
  return key.toLowerCase();
}

/// 从统一详情构造 `matched_meta_json` 的快照（写回用元数据）。
///
/// `tags` 已过 `sanitizeFavoriteTags`（与写回 download / 收藏夹的口径一致）；
/// [sourceName] 由调用方给（源显示名）；缺省回退 `detail.sourceKey`。
VeneraMatchMeta veneraMatchMetaFromDetail(
  OnlineComicDetail detail, {
  String? sourceName,
}) {
  return VeneraMatchMeta(
    title: _cleanText(detail.title),
    author: _cleanText(detail.author),
    cover: _cleanText(detail.coverUrl),
    tags: sanitizeFavoriteTags(detail.tags),
    uploader: _cleanText(detail.uploader),
    subTitle: _cleanText(detail.subTitle),
    pageCount: detail.pageCount,
    sourceName: _cleanText(sourceName) ?? _cleanText(detail.sourceKey),
  );
}

/// 从统一详情 + 源显示名构造写回 download 行的参数。
///
/// **EH 特例（§14.13 M3）**：`comicId` 写 `detail.target`（完整画廊链接）——
/// 本地详情页的「在线详情」入口按完整链接打开；其它源写 `detail.id`。
VeneraMatchDownloadWriteback veneraMatchWritebackForDetail(
  OnlineComicDetail detail, {
  String? sourceName,
}) {
  final detailSourceKey = detail.sourceKey.trim();
  final isEh = detailSourceKey.toLowerCase() == 'ehentai';
  final rawComicId = isEh ? detail.target : detail.id;
  final comicId = rawComicId.trim().isEmpty ? detail.target.trim() : rawComicId.trim();
  final meta = veneraMatchMetaFromDetail(detail, sourceName: sourceName);
  return VeneraMatchDownloadWriteback(
    sourceKey: veneraDownloadSourceKeyForDetailSource(detailSourceKey),
    comicId: comicId,
    sourceName: meta.sourceName,
    cover: meta.cover,
    tags: meta.tags,
    uploader: meta.uploader,
    subTitle: meta.subTitle,
    pageCount: meta.pageCount,
  );
}

/// 从 matched 行重建回放参数；输入不完整（旧数据）返回 null → 调用方重置到基线档。
///
/// 回放输入 = `matched_meta_json` + `matched_source_key` + `matched_comic_id` +
/// `matched_target`（§14.13 M1）——staging 重建会把 download 行 json 洗回
/// `sourceKey='venera_import'` / `comicId=''`，只回放 meta 不够，必须一并写回
/// `sourceKey` 与 `comicId`。
VeneraMatchDownloadWriteback? veneraMatchWritebackForReplay(
  VeneraMatchEntry entry,
) {
  if (!entry.hasReplayInput) return null;
  final meta = entry.matchedMeta;
  if (meta == null) return null;
  final detailSourceKey = entry.matchedSourceKey!.trim();
  final downloadKey = veneraDownloadSourceKeyForDetailSource(detailSourceKey);
  if (downloadKey.isEmpty) return null;
  // EH 的 comicId 必须写完整链接（= matched_target）；其它源写 matched_comic_id。
  final isEh = detailSourceKey.toLowerCase() == 'ehentai';
  final rawComicId = isEh ? entry.matchedTarget! : entry.matchedComicId!;
  final comicId = rawComicId.trim();
  if (comicId.isEmpty) return null;
  return VeneraMatchDownloadWriteback(
    sourceKey: downloadKey,
    comicId: comicId,
    sourceName: meta.sourceName ?? detailSourceKey,
    cover: meta.cover,
    tags: meta.tags,
    uploader: meta.uploader,
    subTitle: meta.subTitle,
    pageCount: meta.pageCount,
  );
}

String? _cleanText(String? value) {
  final text = value?.trim() ?? '';
  return text.isEmpty ? null : text;
}
