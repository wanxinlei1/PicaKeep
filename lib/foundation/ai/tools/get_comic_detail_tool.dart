import 'dart:async';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/comic_source/js_source/models.dart' show JsComicDetail;

import 'package:picakeep/foundation/ai_cover_loader.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/untranslated_tags/untranslated_tag_coordinator.dart';

import '../ai_comic_detail_json.dart';
import '../ai_js_sources.dart';
import '../ai_settings.dart';
import '../ai_sources.dart';
import '../ai_tool.dart';

export '../ai_comic_detail_json.dart' show flattenEhTags;

/// 内置 6 源的静态顺序（与历史 schema enum 一致）；当前给 AI 用的 JS 源追加其后。
const List<String> _builtInDetailSources = <String>[
  aiSourcePicacg,
  aiSourceJm,
  aiSourceEhentai,
  aiSourceNhentai,
  aiSourcePixiv,
  aiSourceKomiic,
];

/// 只读漫画详情查询工具：内置 6 源 + 当前给 AI 用的 JS 自定源（127 §D）。
///
/// 取数统一走 `fetchOnlineComicDetail`（缓存 / 单飞 / 失败分类 / 15s 超时），
/// 再由 `aiComicDetailJson` 转回逐源旧 JSON 形状（模型/测试看到的字段与形态
/// 保持不变；JS 源走 127 新定的 JS 形状）；封面、视觉、标签观测、能力开关等
/// AI 自有层仍留在本工具。
/// 本工具只读，不调用任何 `OnlineDownloadManager.instance.enqueueXxx`，
/// 不入队、不触发下载。
class GetComicDetailTool extends AiTool {
  const GetComicDetailTool({this.detailFetcher});

  /// 测试注入：只替换「按源取详情」这一层；生产为 null（走统一入口默认分派）。
  final OnlineComicDetailFetcher? detailFetcher;

  @override
  String get name => 'get_comic_detail';

  @override
  String get description =>
      '按源和漫画ID获取完整详情，仅查看不下载。默认仅返回文字和封面URL；找相似、核对系列或明确查看封面时可 include_cover=true，视觉开启才发送实际图片附件。';

  @override
  Map<String, Object?> get parametersSchema {
    // 127 §D：与 search_online 同口径——有 allowedSources 限制时由
    // `constrainAiToolSchemasBySources` 用 `orderedAiSourceKeys()` 覆盖 enum，
    // 无限制时这里动态加 active JS 源，模型才能拿搜索返回的 JS source 查详情。
    final jsSources = aiActiveJsSourceKeys();
    final sources = <String>[..._builtInDetailSources, ...jsSources];
    final builtIn = _builtInDetailSources.join(' / ');
    return {
      'type': 'object',
      'properties': {
        'source': {
          'type': 'string',
          'enum': sources,
          'description': jsSources.isEmpty
              ? '在线源：$builtIn。JS 自定源：custom_js_<key>（当前未启用）'
              : '在线源：$builtIn。JS 自定源：custom_js_<key>'
                  '（当前启用：${jsSources.join('、')}）',
        },
        'id': {
          'type': 'string',
          'description': '漫画/画廊ID或ehentai完整链接；JS 自定源传 search_online '
              '结果里的 id 原文（也接受 js:custom_js_<key>:<id> 包装）',
        },
        'include_cover': {
          'type': 'boolean',
          'default': false,
          'description':
              '仅找相似、核对系列需要视觉比较或用户明确看封面时开启；普通搜索、详情、下载保持false。图片失败不影响详情文本，每用户轮含用户图最多4张。',
        },
      },
      'required': ['source', 'id'],
    };
  }

  @override
  Future<AiToolResult> execute(Map<String, dynamic> args) async {
    return executeWithContext(
      args,
      AiToolExecutionContext(
          operationId: 'ai-direct-${DateTime.now().microsecondsSinceEpoch}'),
    );
  }

  @override
  Future<AiToolResult> executeWithContext(
    Map<String, dynamic> args,
    AiToolExecutionContext context,
  ) async {
    final source = normalizeAiSource(args['source']);
    final id = args['id']?.toString().trim() ?? '';
    if (source == null) return const AiToolResult.failure('unsupported source');
    if (id.isEmpty) return const AiToolResult.failure('id is required');
    final isJsSource = isAiJsSourceKey(source);
    if (isJsSource) {
      // 127 §D：JS 自定源的作品 id 由源自己解释——数字、带 `.`/`/`/`:` 的编号，
      // 甚至完整 URL 都可能（见 `JsComicIdentity` 与 `onlineDetailCanonicalTarget`），
      // 不能套内置源的 `^[a-zA-Z0-9_-]+$` 字符白名单。这里只剥宿主写入的
      // `js:custom_js_<key>:<id>` 包装（同源；嵌套也剥）；包装串源或残缺时
      // `normalizeAiDetailId` 返回空串 → 在下方任务取数前明确拒绝。
      if (normalizeAiDetailId(source, id).isEmpty) {
        return const AiToolResult.failure('作品标识无效或缺失');
      }
    } else if (source != aiSourceEhentai &&
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id)) {
      return const AiToolResult.failure('漫画ID不可包含URL或本地路径');
    }
    // JS 自定源必须先「已安装且启用」：统一入口对 JS 不判 isEnabled（122 已知
    // 边界），这里在取数前明确拦下并给可读文案；内置源仍由
    // `AiCoverScope.capture`（requireOnline）/ 各网络层自检，行为不变。
    if (isJsSource) {
      final jsSource = ComicSource.find(source);
      if (jsSource == null) {
        return const AiToolResult.failure('unsupported source');
      }
      if (!jsSource.isEnabled) {
        return const AiToolResult.failure('JS 源已停用，请先在来源设置里启用');
      }
      // 「给 AI 用的 JS 源」闸门（127）：能力开关开 ∧ 已勾选（active 集合）。
      // 与 search_online / download_comic / 队列同一口径；schema enum 不含未激活源，
      // 但模型仍可能凭历史上下文传入，本地必须拒绝。放在 isEnabled 之后：停用先给
      // 可读原因。
      if (!aiActiveJsSourceKeys().contains(source)) {
        return const AiToolResult.failure('unsupported source');
      }
    }
    if (!isAiCapabilityEnabled(name)) {
      return const AiToolResult.failure('查看漫画详情能力已关闭');
    }
    final includeCover = args['include_cover'] == true;
    final AiCoverScope scope;
    try {
      // Text-only gallery links retain their existing pagination/warning
      // parameters. Identity uses the same gallery's canonical link; image
      // requests continue to require the strict, parameter-free form.
      final identityLink = source == aiSourceEhentai && !includeCover
          ? id.split(RegExp(r'[?#]')).first
          : id;
      scope = AiCoverScope.capture(source,
          galleryLink: source == aiSourceEhentai ? identityLink : null);
    } catch (error) {
      return AiToolResult.failure('无法查看此来源详情：$error');
    }

    // 只有真正要用 raw 取封面时才要求统一入口带 raw（传 `includeRawDetail:true`
    // 会绕过完整缓存与单飞，等价旧「每次直连」）；其余情况吃 5 分钟完整缓存 +
    // 单飞。这里的条件必须与 `_finish` 里的视觉判断完全一致。
    final needsRawForCover = includeCover &&
        context.visionEnabled &&
        appdata.settings[aiModelSupportsVisionSettingIndex] == '1';
    final result = await fetchOnlineComicDetail(
      sourceKey: source,
      target: normalizeAiDetailId(source, id),
      detailFetcher: detailFetcher,
      includeRawDetail: needsRawForCover,
    );
    if (!result.isSuccess) {
      // 旧前置校验已挡住非法 source；若统一入口仍报 unsupportedSource，
      // 保持旧文案（正常不会发生）。
      if (result.failureKind == OnlineComicDetailFailureKind.unsupportedSource) {
        return const AiToolResult.failure('unsupported source');
      }
      return AiToolResult.failure(result.errorMessage ?? '详情获取失败');
    }
    final detail = result.detail!;
    final data = aiComicDetailJson(detail);
    if (source == aiSourceEhentai || source == aiSourceNhentai) {
      unawaited(_observeTags(
        source: source,
        comicId: detail.id,
        flatTags: flattenEhTags(detail.tagCategories),
        categorizedTags: detail.tagCategories,
        operationId: context.operationId,
      ));
    }
    return _finish(data, result.rawDetail, context, scope, includeCover,
        source: source);
  }

  Future<AiToolResult> _finish(
      Map<String, Object?> data,
      Object? rawDetail,
      AiToolExecutionContext context,
      AiCoverScope scope,
      bool includeCover,
      {required String source}) async {
    bool current() =>
        scope.isCurrent &&
        isAiCapabilityEnabled(name) &&
        (context.isCurrent?.call() ?? true) &&
        context.imageAbortSignal?.isAborted != true;
    if (!current()) return const AiToolResult.failure('来源、账号已改变或请求已停止，未使用晚到详情');
    AiToolResult text(String status, String message) => AiToolResult.success({
          ...data,
          'cover_status': status,
          'cover_message': message,
        });
    if (!includeCover) return text('not_requested', '仅获取详情文本和封面地址，尚未查看实际图片');
    if (!context.visionEnabled ||
        appdata.settings[aiModelSupportsVisionSettingIndex] != '1') {
      return text('vision_disabled', '当前模型未声明支持视觉；未发送封面图片，不能据URL判断画面');
    }
    final raw = rawDetail;
    if (raw == null) {
      // 防御兜底：走到这里说明 include_cover 且视觉可用，统一入口应带 raw；
      // 正常不会发生。文案与封面读取失败一致，文本详情仍可使用。
      return text('failed', '封面读取失败、过大或请求已取消；详情文本仍可使用，未发送实际图片');
    }
    try {
      final AiCoverRequest request;
      if (raw is JsComicDetail) {
        // JS 源封面可能靠源 `comic.onImageLoad` 声明的 headers（Referer 等）：
        // 先异步取头再构造请求（与 JS 下载的封面预取同口径）。运行时取不到 /
        // 取头失败只会退回空头（裸 URL 可能 403），不阻断文本详情；真正的封面
        // 请求仍走 `loadAiCover` 的既有安全链路（URL 准入、禁重定向、体积/像素
        // 上限）。
        request = await AiCoverRequest.fromJsDetail(source, raw);
      } else {
        request = AiCoverRequest.fromDetail(raw);
      }
      // 取头是异步的：期间来源 / 账号 / 视觉设置变了就别再起图片请求（与
      // `imageCurrent` 同一组条件；`loadAiCover` 内部也会再校验一次）。
      if (!current()) {
        return text('unavailable', '来源、账号或视觉设置已改变，未发送图片');
      }
      final identity = '${request.sourceKey}:${request.comicId}';
      data['cover_image_id'] = identity;
      if (context.hasImage?.call(identity) == true) {
        return text('attached', '本轮封面已在图片组中，复用已发送图片');
      }
      if (context.remainingImageSlots <= 0) {
        return text('limit', '本轮最多4张图片，已达上限，未获取封面');
      }
      final image =
          await loadAiCover(request, abortSignal: context.imageAbortSignal);
      bool imageCurrent() =>
          scope.isCurrent &&
          isAiCapabilityEnabled(name) &&
          request.isCurrent &&
          appdata.settings[aiModelSupportsVisionSettingIndex] == '1';
      if (!imageCurrent()) return text('unavailable', '来源、账号或视觉设置已改变，未发送图片');
      return AiToolResult(ok: true, data: {
        ...data,
        'cover_status': 'ready',
        'cover_message': '封面已读取，等待会话附件保存和发送',
      }, images: [
        AiToolImage(
            bytes: image.bytes,
            identity: identity,
            caption:
                '${request.sourceKey} / ${request.comicId} / ${data['title'] ?? ''}',
            isCurrent: imageCurrent)
      ]);
    } catch (_) {
      return text('failed', '封面读取失败、过大或请求已取消；详情文本仍可使用，未发送实际图片');
    }
  }

  Future<void> _observeTags({
    required String source,
    required String comicId,
    required Iterable<String> flatTags,
    required Map<String, List<String>> categorizedTags,
    required String operationId,
  }) async {
    if (operationId.trim().isEmpty || comicId.trim().isEmpty) return;
    try {
      await UntranslatedTagCoordinator.instance.observe(
        UntranslatedTagObservation(
          source: source,
          comicId: comicId,
          flat: flatTags,
          categorized: categorizedTags,
          operationId: operationId,
          context: 'ai-tool-detail',
        ),
      );
    } catch (_) {
      // Tag collection is side data and must never change tool results.
    }
  }
}
