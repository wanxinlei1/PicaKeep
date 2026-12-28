/// 历史记录的在线源与封面鉴权头解析。
///
/// Pixiv 等来源要求 Referer；历史与「我」页通过共享 resolver 补齐源鉴权头，
/// 并统一交给 OnlineImageManager 加载，不能退回裸 NetworkImage。
library;

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/def.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/network/base_comic.dart';

/// 已知 [HistoryType] 与 [ComicSource.key] 的对应关系。
///
/// 这些类型用的是**固定编号**（见 `history.dart` 里 `HistoryType` 的静态
/// getter），不是 `sourceKey.hashCode`，所以必须逐个显式列出。
///
/// 没有列出的：`hitomi` / `htmanga` 目前没有内置源实现；
/// `other` / `localAlbum` 不是在线漫画。
String? _sourceKeyForKnownHistoryType(HistoryType type) {
  if (type == HistoryType.picacg) return 'picacg';
  if (type == HistoryType.ehentai) return 'ehentai';
  if (type == HistoryType.jmComic) return 'jm';
  if (type == HistoryType.nhentai) return 'nhentai';
  if (type == HistoryType.pixiv) return 'pixiv';
  return null;
}

/// [History] 条目所属的在线源；本地条目或未知源返回 `null`。
ComicSource? comicSourceForHistory(History item) {
  final knownKey = _sourceKeyForKnownHistoryType(item.type);
  if (knownKey != null) {
    return ComicSource.find(knownKey);
  }
  if (item.type == HistoryType.other || item.type == HistoryType.localAlbum) {
    return null;
  }
  // 自定义源（含 Komiic）：HistoryType 由 `sourceKey.hashCode` 构造
  // （见 `read_history_helper.dart` 的 `_historyTypeForDownload`）。
  //
  // 历史/下载侧的 sourceKey 大小写**不一定**等于 `ComicSource.key`：
  // Komiic 在那边写作 `'Komiic'`、注册表里是 `'komiic'`，hashCode 完全不同，
  // 所以首字母大写的变体也要试一遍。
  for (final key in builtInSources) {
    final candidates = <String>[
      key,
      if (key.isNotEmpty) '${key[0].toUpperCase()}${key.substring(1)}',
    ];
    for (final candidate in candidates) {
      if (HistoryType(candidate.hashCode) == item.type) {
        return ComicSource.find(key);
      }
    }
  }
  return null;
}

/// 历史条目的网络封面鉴权头；源未提供钩子时返回空表，仍使用统一磁盘缓存。
Map<String, String> historyCoverHeaders(History item) {
  final source = comicSourceForHistory(item);
  final builder = source?.imageHeadersBuilder;
  if (source == null || builder == null) {
    return const <String, String>{};
  }
  // 现有所有 `imageHeadersBuilder` 实现都**不使用**传入的 comic
  // （Pixiv / Komiic / nhentai / picacg 是常量，EH 用全局会话，JM 调全局取头），
  // 所以这里用一个只携带封面信息的轻量实体即可。
  return builder(
        CustomComic(
          item.title,
          item.subtitle,
          item.cover,
          item.target,
          const <String>[],
          '',
          source.key,
        ),
      ) ??
      const <String, String>{};
}
