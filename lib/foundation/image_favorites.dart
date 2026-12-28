import 'dart:convert';

import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/pixiv_library_merge_history_barrier.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:picakeep/foundation/state_controller.dart';

/// Local image bookmark stored in [HistoryManager] SQLite (`image_favorites` table).
class ImageFavorite {
  final String id;
  final String imagePath;
  final String title;
  final int ep;
  final int page;
  final Map<String, dynamic> otherInfo;

  const ImageFavorite(
    this.id,
    this.imagePath,
    this.title,
    this.ep,
    this.page,
    this.otherInfo,
  );
}

class ImageFavoriteManager {
  static Database get _db => HistoryManager().database;
  static List<Database> get _dbs => HistoryManager().databases;

  static String _favoriteKey(String id, int ep, int page) => '$id::$ep::$page';

  /// image_favorites 与 history 同处 history.db：历史合并的备份/重映射阶段
  /// 不得并发写这张表，否则备份快照/事务会读到漂移数据。同步写入口无法
  /// await 屏障，只能在 armed/writerHeld/draining/journal pending 时拒绝。
  static void _ensureWritableForHistoryDb() {
    final barrier = HistoryWriteBarrier.instance;
    if (barrier.isBusy || barrier.isMergePending) {
      throw const HistoryWriteBlocked(
        'Pixiv 库合并/历史写屏障进行中，暂时不能修改图片收藏；请完成或恢复合并后再试',
        operation: 'image-favorites',
      );
    }
    // 合并完成后 barrier idle 时，冷启动只读句柄要按需升级为可写。
    HistoryManager().ensureWritableForDirectWrite();
  }

  static ImageFavorite _fromRow(Row row) {
    return ImageFavorite(
      row["id"] as String,
      row["cover"] as String,
      row["title"] as String,
      row["ep"] as int,
      row["page"] as int,
      jsonDecode(row["other"] as String) as Map<String, dynamic>,
    );
  }

  static void _notifyUpdated() {
    Future.microtask(() {
      StateController.findOrNull<SimpleController>(tag: "me_page")?.update();
      StateController.findOrNull<SimpleController>(tag: "image_favorites_page")
          ?.update();
    });
  }

  /// 供导入流程在**批量**写库后刷新图片收藏相关页面。
  ///
  /// 默认的 [add] 是逐条写 + 逐条通知；导入一次可能写入上千行，逐行通知会让
  /// 页面在导入过程中反复重建。导入方在自己的事务提交后调一次本方法即可。
  static void notifyImported() => _notifyUpdated();

  static void add(ImageFavorite favorite) {
    _ensureWritableForHistoryDb();
    _db.execute(
      """
      insert into image_favorites(id, title, cover, ep, page, other)
      values(?, ?, ?, ?, ?, ?);
    """,
      [
        favorite.id,
        favorite.title,
        favorite.imagePath,
        favorite.ep,
        favorite.page,
        jsonEncode(favorite.otherInfo),
      ],
    );
    _notifyUpdated();
  }

  static List<ImageFavorite> getAll() {
    final merged = <String, ImageFavorite>{};
    for (final db in _dbs) {
      final res = db.select("select * from image_favorites;");
      for (final row in res) {
        final item = _fromRow(row);
        merged.putIfAbsent(
          _favoriteKey(item.id, item.ep, item.page),
          () => item,
        );
      }
    }
    return merged.values.toList();
  }

  static void delete(ImageFavorite favorite) {
    _ensureWritableForHistoryDb();
    for (final db in _dbs) {
      db.execute(
        """
        delete from image_favorites
        where id = ? and ep = ? and page = ?;
      """,
        [favorite.id, favorite.ep, favorite.page],
      );
    }
    _notifyUpdated();
  }

  static bool exist(String id, int ep, int page) {
    for (final db in _dbs) {
      final res = db.select(
        """
        select 1 from image_favorites
        where id = ? and ep = ? and page = ?
        limit 1;
      """,
        [id, ep, page],
      );
      if (res.isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  static int get length => getAll().length;

  static ImageFavorite fromHitomiFile(
    String id,
    String name,
    String author,
    String type,
    String coverPath,
    String hash,
  ) {
    return ImageFavorite(
      id,
      coverPath,
      name,
      0,
      0,
      {'author': author, 'type': type, 'hash': hash},
    );
  }
}
