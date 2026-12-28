/// 探索页快照的 BaseComic 序列化分发入口。
///
/// 单独成文件，避免 base_comic.dart 循环引用六个 brief 模型。
library;

import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/komiic_network/komiic_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/picacg_network/picacg_brief_models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';

/// 按 `kind` 字段恢复具体 [BaseComic] 子类。
///
/// [baseComicFromJson] 是探索快照的反序列化入口，不要在网络解析路径里调用。
BaseComic baseComicFromJson(String kind, Map<String, dynamic> json) {
  return switch (kind) {
    'jm' => JmComicBrief.fromJson(json),
    'picacg' => PicacgComicItemBrief.fromJson(json),
    'eh' => EhGalleryBrief.fromJson(json),
    'nhentai' => NhentaiComicBrief.fromJson(json),
    'komiic' => KomiicComicBrief.fromJson(json),
    'pixiv' => PixivComicBrief.fromJson(json),
    'declarative' => DeclarativeDetail.fromJson(json),
    String k when k.startsWith('custom_') => CustomComic.fromJson(json, k),
    _ => throw ArgumentError('Unknown BaseComic kind: $kind'),
  };
}
