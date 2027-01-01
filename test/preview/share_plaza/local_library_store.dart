/// 本机下载库快照（设计稿 mock）：判断清单内哪些条目「本地已下载」。
///
/// 真实实现直接读本机下载库，用来源适配器给的稳定 key（来源 + sourceId /
/// gallery key）与清单条目求交集；这里用同一套 key 规则的演示集合模拟已经
/// 下载过的条目。下载过的条目在清单详情里显示「已下载」，并计入下载覆盖；
/// 不要求从这份清单里重新下载一次。
library;

import 'package:flutter/foundation.dart';

import 'models.dart';

/// 条目的本机下载库稳定 key。
///
/// 优先用 `sourceName + sourceId`（jm/nh/pixiv/komiic 等有意义的 ID）；没有
/// sourceId 的来源退化为 `sourceName + title + author` 的 mock 回退键；真实
/// 接入时应由各来源适配器提供稳定 key，而不是只靠标题。
String shareItemLibraryKey(ShareItem item) {
  final String source = item.sourceName.trim().toLowerCase();
  final String sourceId = item.sourceId?.trim() ?? '';
  if (sourceId.isNotEmpty) return '$source:$sourceId'.toLowerCase();
  return '$source:${item.title.trim().toLowerCase()}:'
          '${item.author.trim().toLowerCase()}'
      .toLowerCase();
}

class PlazaLocalLibraryStore extends ChangeNotifier {
  PlazaLocalLibraryStore._();

  static final PlazaLocalLibraryStore instance = PlazaLocalLibraryStore._();

  /// 演示用“本机已经下载过”的条目 key（来自 mock 的 sourceName + sourceId）：
  /// 猫与旧书店、雨夜慢车、晚班车第七节车厢。跨清单共用的条目（如雨夜慢车
  /// 同时出现在雨天清单与深夜清单）都会命中「已下载」。
  static const Set<String> _seedDownloadedKeys = <String>{
    'komiic:kc10482',
    'pixiv:10482736',
    '禁漫:jm1254780',
  };

  Set<String> _downloadedKeys = <String>{..._seedDownloadedKeys};

  bool isLocallyDownloaded(ShareItem item) =>
      _downloadedKeys.contains(shareItemLibraryKey(item));

  /// 演示数据重置：回到初始本地下载库快照。
  void reset() {
    _downloadedKeys = <String>{..._seedDownloadedKeys};
    notifyListeners();
  }
}
