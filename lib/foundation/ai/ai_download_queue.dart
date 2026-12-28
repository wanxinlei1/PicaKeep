import 'dart:io';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/komiic_network/komiic_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';
import 'ai_comic_detail_json.dart';
import 'ai_js_sources.dart';
import 'ai_result_item.dart';
import 'ai_cover_owners.dart';
import 'ai_sources.dart';

/// AI 下载队列：持久化的待下载漫画清单。
///
/// 单例 ChangeNotifier，持有 [List<AiResultItem>]。
/// 去重键：`source:id` 组合。
///
/// 33号计划：入队循环（[startDownload]/[startAll]）搬迁到本类内部，
/// 不依赖 `BuildContext`/页面 State 生命周期，页面退出不会中断循环。
class AiDownloadQueue extends ChangeNotifier {
  AiDownloadQueue._();

  static final AiDownloadQueue instance = AiDownloadQueue._();

  List<AiResultItem> _items = [];

  /// 当前队列（只读视图）。
  List<AiResultItem> get items => List.unmodifiable(_items);

  /// 正在发起下载的条目 key 集合（key = 'source:id'）。供页面 UI 订阅展示
  /// "正在发起下载"高亮态；循环体本身不依赖此集合的存在与否继续执行。
  final Set<String> downloading = {};

  /// 是否有 [startAll] 正在跑，防止用户重复点击"全部开始下载"造成重入。
  bool _startingAll = false;
  bool get isStartingAll => _startingAll;

  static String itemKey(AiResultItem item) => '${item.source}:${item.id}';

  // ────────────────────────────────────────────────────────
  //  下载入队循环（原页面 State 里的 _startDownload/_startAll，
  //  33号计划搬迁至此，脱离 Page State 生命周期）
  // ────────────────────────────────────────────────────────

  /// 把一条 AI 队列条目转换为 [OnlineDownloadManager] 任务并入队。
  ///
  /// 取数统一走 `fetchOnlineComicDetail`（`includeRawDetail:true`：入队需要源原始
  /// 对象，且与旧「每次直连」等价）；支持六个内置源（[aiDownloadableSources]）
  /// 与当前给 AI 用的 JS 自定源（`aiActiveJsSourceKeys()`：能力开关开 ∧ 已勾选
  /// ∩ 已安装且启用）。未激活 / 未勾选的 JS 源与未知来源回旧文案
  /// `不支持的来源: …`。成功入队（或已存在于下载管理器中）后会从本队列移除该
  /// 条目并返回 `true`；查询/入队失败时记录日志、保留条目在队列中，返回
  /// `false`。不依赖 `BuildContext`，调用方（页面）销毁不会中断本方法的执行。
  ///
  /// [detailFetcher] 仅测试注入：只替换「按源取详情」这一层；生产为 null
  /// （走统一入口默认分派）。
  Future<bool> startDownload(AiResultItem item,
      {OnlineComicDetailFetcher? detailFetcher}) async {
    final result =
        await startDownloadWithReason(item, detailFetcher: detailFetcher);
    return result.ok;
  }

  /// 与 [startDownload] 同一套流程，但把失败原因带出给界面（125 号计划 P1）。
  ///
  /// 成功时返回 `(ok: true, error: null)`；失败时 `ok == false` 且 `error` 非空、
  /// 是可直接展示给用户的原因（与 `_logStartDownloadError` 记录的文案同源）。
  /// 失败仍保留队列条目；成功仍移除条目。会话/页面只读它做 SnackBar 文案。
  Future<({bool ok, String? error})> startDownloadWithReason(
      AiResultItem item,
      {OnlineComicDetailFetcher? detailFetcher}) async {
    final key = itemKey(item);
    if (downloading.contains(key)) {
      return (ok: false, error: '该条目正在下载中');
    }
    downloading.add(key);
    notifyListeners();

    try {
      final source = item.source;
      // 可下载来源 = 六个内置源 ∨ 当前给 AI 用的 JS 自定源。队列里可能残留
      // 「曾经激活、后来关开关 / 取消勾选 / 停用 / 卸载」的 JS 条目：在这里
      // 复算一次，未激活即按不支持的来源处理（不取数、不写下载任务）。
      final jsKey = jsKeyOfAiJsSource(source);
      if (!aiDownloadableSources.contains(source) &&
          !(jsKey != null && aiActiveJsSourceKeys().contains(source))) {
        final message = '不支持的来源: $source';
        _logStartDownloadError(item, message);
        return (ok: false, error: message);
      }
      final result = await fetchOnlineComicDetail(
        sourceKey: source,
        target: normalizeAiDetailId(source, item.id),
        detailFetcher: detailFetcher,
        includeRawDetail: true,
      );
      if (!result.isSuccess) {
        final message = result.errorMessage ?? '详情获取失败';
        _logStartDownloadError(item, message);
        return (ok: false, error: message);
      }
      final raw = result.rawDetail;
      // 按 raw 实际类型入队（旧代码直接拿网络返回的 res.data）。
      final Res<bool> enq = switch (source) {
        aiSourcePicacg when raw is PicacgComicItem =>
          await OnlineDownloadManager.instance.enqueuePicacg(raw),
        aiSourceJm when raw is JmComicInfo =>
          await OnlineDownloadManager.instance.enqueueJm(raw),
        aiSourceEhentai when raw is Gallery =>
          await OnlineDownloadManager.instance.enqueueEhentai(raw),
        aiSourceNhentai when raw is NhentaiComic =>
          await OnlineDownloadManager.instance.enqueueNhentai(raw),
        aiSourcePixiv when raw is PixivComicInfo =>
          await OnlineDownloadManager.instance.enqueuePixiv(raw),
        aiSourceKomiic when raw is KomiicComicInfo =>
          await OnlineDownloadManager.instance.enqueueKomiic(raw),
        // JS 自定源：raw 必为 `JsComicDetail`（统一入口的 JS 分支原样带回）。
        // 入队前取运行时并复用 `enqueueJsSource` 的校验 / 封面头预取 / 全部章节口径。
        _ when jsKey != null && raw is JsComicDetail =>
          await _enqueueJsSource(jsKey, raw),
        _ => const Res<bool>.error('详情数据异常，无法加入下载队列'),
      };
      if (enq.error) {
        final message = enq.errorMessageWithoutNull;
        _logStartDownloadError(item, message);
        return (ok: false, error: message);
      }

      // 入队成功，从 AI 待下载队列中移除
      await remove(item);
      return (ok: true, error: null);
    } catch (e, s) {
      LogManager.addLog(
        LogLevel.error,
        'AiDownloadQueue',
        'startDownload(${item.source}:${item.id}) failed: $e\n$s',
      );
      return (ok: false, error: '入队异常，请稍后重试');
    } finally {
      downloading.remove(key);
      notifyListeners();
    }
  }

  void _logStartDownloadError(AiResultItem item, String message) {
    LogManager.addLog(
      LogLevel.warning,
      'AiDownloadQueue',
      'startDownload(${item.source}:${item.id}) failed: $message',
    );
  }

  /// JS 自定源入队：取运行时（优先复用已建引擎）→ `enqueueJsSource`（全部章节）。
  ///
  /// 取不到运行时（源已停用 / 引擎建造失败 / 源文件问题等）时把
  /// [jsRuntimeFailureMessage] 的用户可读原因转成 `Res.error`，调用方沿用统一
  /// 失败出口（记日志 + 保留队列条目 + 返回可展示原因）。
  Future<Res<bool>> _enqueueJsSource(
      String jsKey, JsComicDetail detail) async {
    final outcome = await acquireJsRuntime(jsKey);
    if (outcome is! JsRuntimeReady) {
      return Res<bool>.error(jsRuntimeFailureMessage(outcome));
    }
    return OnlineDownloadManager.instance
        .enqueueJsSource(outcome.runtime, detail);
  }

  /// 串行遍历当前队列快照，依次入队，返回成功/失败条数。
  ///
  /// 脱离页面 State 生命周期：调用方（页面）销毁不会中断循环，循环体挂在本
  /// 单例上持续跑完。遍历 `_items` 全量（含当前 R18 隐藏源条目）是既有行为，
  /// 不按可见性收窄。
  ///
  /// [_startingAll] 防止重入：若已有一轮 [startAll] 在跑，后续调用直接返回，
  /// 返回 `(ok: 0, failed: 0)`，避免用户重复点击"全部开始下载"导致同一批条目
  /// 被并发处理多次。
  Future<({int ok, int failed})> startAll() async {
    if (_startingAll) return (ok: 0, failed: 0);
    _startingAll = true;
    try {
      final snapshot = List<AiResultItem>.from(_items);
      var ok = 0;
      var failed = 0;
      for (final item in snapshot) {
        final result = await startDownloadWithReason(item);
        if (result.ok) {
          ok++;
        } else {
          failed++;
        }
      }
      return (ok: ok, failed: failed);
    } finally {
      _startingAll = false;
    }
  }

  // ────────────────────────────────────────────────────────
  //  文件路径
  // ────────────────────────────────────────────────────────

  static String _file() =>
      '${App.dataPath}${Platform.pathSeparator}ai_download_queue.json';

  // ────────────────────────────────────────────────────────
  //  加载
  // ────────────────────────────────────────────────────────

  /// 从磁盘读取并反序列化队列。应用启动时调用一次。
  Future<void> load() async {
    try {
      final file = File(_file());
      if (await FileSystemEntity.type(file.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        await syncAiDownloadQueueCoverOwnersAfterStorageChange();
        return;
      }

      final content = await file.readAsString();
      final jsonList = jsonDecode(content) as List<dynamic>;
      _items = jsonList
          .whereType<Map<String, dynamic>>()
          .map(AiResultItem.fromJson)
          .toList();
      notifyListeners();
      await syncAiDownloadQueueCoverOwnersAfterStorageChange();
    } catch (e) {
      debugPrint('AiDownloadQueue.load failed: $e');
      await markAiDownloadQueueCoverOwnersFailed();
    }
  }

  // ────────────────────────────────────────────────────────
  //  写入操作
  // ────────────────────────────────────────────────────────

  /// 批量追加条目，按 `source:id` 去重后保存；`source` 非法或为空的条目会被跳过、不入队。
  ///
  /// 返回被跳过的条目数（含"来源非法"与"重复去重"两类）。
  Future<int> addItems(List<AiResultItem> newItems) async {
    final existingKeys = _items.map(_key).toSet();
    final valid = newItems.where((e) => isSupportedAiSource(e.source));
    final toAdd = valid.where((e) => !existingKeys.contains(_key(e))).toList();
    final skipped = newItems.length - toAdd.length;
    _items.addAll(toAdd);
    if (toAdd.isNotEmpty) {
      notifyListeners();
      await _save();
    }
    return skipped;
  }

  /// 移除单条条目后保存。
  Future<void> remove(AiResultItem item) async {
    final before = _items.length;
    _items.removeWhere((e) => _key(e) == _key(item));
    if (_items.length != before) {
      notifyListeners();
      await _save();
    }
  }

  /// 批量移除条目后一次性保存（供多选批量删除调用）。
  Future<void> removeAll(List<AiResultItem> toRemove) async {
    if (toRemove.isEmpty) return;
    final keysToRemove = toRemove.map(_key).toSet();
    final before = _items.length;
    _items.removeWhere((e) => keysToRemove.contains(_key(e)));
    if (_items.length != before) {
      notifyListeners();
      await _save();
    }
  }

  /// 清空整个队列后保存。
  Future<void> clear() async {
    if (_items.isEmpty) return;
    _items = [];
    notifyListeners();
    await _save();
  }

  // ────────────────────────────────────────────────────────
  //  持久化
  // ────────────────────────────────────────────────────────

  Future<void> _save() async {
    try {
      final jsonList = _items.map((item) => item.toJson()).toList();
      final file = File(_file());
      await file.writeAsString(jsonEncode(jsonList));
      await syncAiDownloadQueueCoverOwnersAfterStorageChange();
    } catch (e) {
      debugPrint('AiDownloadQueue._save failed: $e');
      await markAiDownloadQueueCoverOwnersFailed();
    }
  }

  // ────────────────────────────────────────────────────────
  //  辅助
  // ────────────────────────────────────────────────────────

  /// 去重键：`source:id`。
  static String _key(AiResultItem item) => '${item.source}:${item.id}';
}
