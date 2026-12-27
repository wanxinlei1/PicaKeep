import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/eh_network/get_gallery_id.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/komiic_network/komiic_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';

import '../ai_comic_detail_json.dart';
import '../ai_js_sources.dart';
import '../ai_sources.dart';
import '../ai_tool.dart';

/// 按源和 ID 取详情并加入在线下载队列的 AI 工具。
///
/// 取数统一走 `fetchOnlineComicDetail`（`includeRawDetail:true`：入队需要源原始
/// 对象，且与旧「每次直连」等价）；支持六个内置源（picacg / jm / ehentai /
/// nhentai / pixiv / komiic）与**当前给 AI 用的 JS 自定源**
/// （`aiActiveJsSourceKeys()`：能力开关开 ∧ 已勾选 ∩ 已安装且启用）。未激活的
/// JS 源与未知源同回 `unsupported source`；执行前复算一次，不信任模型入参/旧快照。
class DownloadComicTool extends AiTool {
  const DownloadComicTool({this.detailFetcher});

  /// 测试注入：只替换「按源取详情」这一层；生产为 null（走统一入口默认分派）。
  final OnlineComicDetailFetcher? detailFetcher;

  @override
  String get name => 'download_comic';

  @override
  String get description =>
      '按源和漫画ID获取详情并加入在线下载队列。一次一本，直接入队。'
      '支持六个内置源与当前给 AI 用的 JS 自定源。';

  @override
  Map<String, Object?> get parametersSchema => <String, Object?>{
        'type': 'object',
        'properties': <String, Object?>{
          'source': <String, Object?>{
            'type': 'string',
            'enum': <String>[
              aiSourcePicacg,
              aiSourceJm,
              aiSourceEhentai,
              aiSourceNhentai,
              aiSourcePixiv,
              aiSourceKomiic,
              // 127 号计划：当前给 AI 用的 JS 自定源动态追加在内置 6 源之后
              // （与 `orderedAiSourceKeys` 同序）。未激活/未勾选/停用的源不进
              // enum；工具执行时仍以 `aiActiveJsSourceKeys()` 复核。
              ...aiActiveJsSourceKeys(),
            ],
            'description': '来源。内置源：picacg / jm / ehentai / nhentai / '
                'pixiv / komiic；当前给 AI 用的 JS 自定源用其 sourceKey'
                '（custom_js_<key>，如 custom_js_wnacg）。',
          },
          'id': {'type': 'string', 'description': '漫画/画廊ID或ehentai完整链接'},
        },
        'required': <String>['source', 'id'],
      };

  @override
  Future<AiToolResult> execute(Map<String, dynamic> args) async {
    final source = normalizeAiSource(args['source']);
    final id = args['id']?.toString().trim() ?? '';
    if (source == null) return const AiToolResult.failure('unsupported source');
    if (id.isEmpty) return const AiToolResult.failure('id is required');
    // 下载白名单：六个内置源 ∨ 当前给 AI 用的 JS 自定源（能力开关开 ∧ 已勾选
    // ∩ 已安装且启用）。未激活 / 未勾选 / 停用的 JS 源与未知源同回旧文案。
    final jsKey = jsKeyOfAiJsSource(source);
    if (!aiDownloadableSources.contains(source) &&
        !(jsKey != null && aiActiveJsSourceKeys().contains(source))) {
      return const AiToolResult.failure('unsupported source');
    }

    final result = await fetchOnlineComicDetail(
      sourceKey: source,
      target: normalizeAiDetailId(source, id),
      detailFetcher: detailFetcher,
      includeRawDetail: true,
    );
    if (!result.isSuccess) {
      return AiToolResult.failure(result.errorMessage ?? '详情获取失败');
    }
    final raw = result.rawDetail;
    // 按 raw 实际类型入队（旧代码直接拿网络返回的 res.data）；taskId / title
    // 按各源既有任务 id 约定从 raw 取（pixiv/komiic 分别为 'pixiv${id}' /
    // 'komiic${id}'，与 OnlineDownloadTask.taskId 口径一致）。
    final ({Res<bool> enqueue, String taskId, String title}) handled =
        switch (source) {
      aiSourcePicacg when raw is PicacgComicItem => (
          enqueue: await OnlineDownloadManager.instance.enqueuePicacg(raw),
          taskId: raw.id,
          title: raw.title,
        ),
      aiSourceJm when raw is JmComicInfo => (
          enqueue: await OnlineDownloadManager.instance.enqueueJm(raw),
          taskId: 'jm${raw.id}',
          title: raw.title,
        ),
      aiSourceEhentai when raw is Gallery => (
          enqueue: await OnlineDownloadManager.instance.enqueueEhentai(raw),
          taskId: getGalleryId(raw.link),
          title: raw.title,
        ),
      aiSourceNhentai when raw is NhentaiComic => (
          enqueue: await OnlineDownloadManager.instance.enqueueNhentai(raw),
          taskId: 'nhentai${raw.id}',
          title: raw.title,
        ),
      aiSourcePixiv when raw is PixivComicInfo => (
          enqueue: await OnlineDownloadManager.instance.enqueuePixiv(raw),
          taskId: 'pixiv${raw.id}',
          title: raw.title,
        ),
      aiSourceKomiic when raw is KomiicComicInfo => (
          enqueue: await OnlineDownloadManager.instance.enqueueKomiic(raw),
          taskId: 'komiic${raw.id}',
          title: raw.title,
        ),
      _ when jsKey != null && raw is JsComicDetail =>
        await _enqueueJsComic(source, jsKey, raw),
      _ => (
          enqueue: const Res<bool>.error('详情数据异常，无法加入下载队列'),
          taskId: '',
          title: '',
        ),
    };
    if (handled.enqueue.error) {
      return AiToolResult.failure(handled.enqueue.errorMessageWithoutNull);
    }
    return AiToolResult.success({
      'taskId': handled.taskId,
      'title': handled.title,
    }, '已加入下载队列');
  }

  /// JS 自定源入队：取运行时（优先复用已建引擎）→ `enqueueJsSource`（默认全部章节）。
  ///
  /// `taskId` 与 [OnlineDownloadManager.jsDownloadId] 同形（JS 源下载记录主键，
  /// 与队列任务 / 已下载记录 / 阅读进度三处共用，不能自拼）；标题取源详情标题。
  /// 取不到运行时（引擎建造失败、源已停用等）或入队被拒时，把用户可读原因放进
  /// `Res.error`，由调用方沿用统一的失败出口。
  Future<({Res<bool> enqueue, String taskId, String title})> _enqueueJsComic(
    String source,
    String jsKey,
    JsComicDetail detail,
  ) async {
    final outcome = await acquireJsRuntime(jsKey);
    if (outcome is! JsRuntimeReady) {
      return (
        enqueue: Res<bool>.error(jsRuntimeFailureMessage(outcome)),
        taskId: '',
        title: '',
      );
    }
    final enqueue = await OnlineDownloadManager.instance
        .enqueueJsSource(outcome.runtime, detail);
    return (
      enqueue: enqueue,
      taskId: OnlineDownloadManager.jsDownloadId(source, detail.id),
      title: detail.title,
    );
  }
}
