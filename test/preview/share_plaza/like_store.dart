/// 分享清单广场 · 点赞状态的会话内存储（设计稿 mock）。
///
/// 点赞与「收藏」是两个独立动作：收藏由广场页的 `_savedListIds` 管，这里只
/// 记点赞。真实实现应落到服务端（按用户 + 清单去重计数）；预览里用一份基础
/// 赞数 + 当前会话是否已赞组成展示值，切换详情再回来仍保留，重置演示数据清空。
library;

import 'package:flutter/foundation.dart';

class PlazaLikeStore extends ChangeNotifier {
  PlazaLikeStore._();

  static final PlazaLikeStore instance = PlazaLikeStore._();

  static const Map<String, int> _baseLikes = <String, int>{
    'rainy-rereads': 46,
    'late-night-pages': 38,
    'after-work-light': 29,
    'book-fair-eight': 52,
    'goodbye-letters': 27,
    'city-corners': 34,
    'train-stories': 18,
    'midnight-screening': 23,
    'last-car': 16,
    'insomnia-eight': 21,
  };

  final Set<String> _likedListIds = <String>{};

  bool isLiked(String listId) => _likedListIds.contains(listId);

  int likeCount(String listId) =>
      (_baseLikes[listId] ?? 0) + (isLiked(listId) ? 1 : 0);

  /// 切换点赞；返回切换后的状态（true = 已赞）。
  bool toggleLike(String listId) {
    final bool liked;
    if (_likedListIds.remove(listId)) {
      liked = false;
    } else {
      _likedListIds.add(listId);
      liked = true;
    }
    notifyListeners();
    return liked;
  }

  void reset() {
    if (_likedListIds.isEmpty) return;
    _likedListIds.clear();
    notifyListeners();
  }
}
