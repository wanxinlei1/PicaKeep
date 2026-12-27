/// AI 详情 JSON 适配层（123 号计划 T1；127 阶段 B 增 JS 自定源形状）。
///
/// 为什么独立：`get_comic_detail` 需要保留 122 统一入口之前对模型/测试暴露的
/// 逐源 JSON（键集合、顺序、author/tags 形态、缺省值必须一致）；
/// `download_comic` 与 `ai_download_queue` 只需要 raw 原文入队，不需要 JSON。
/// 把「统一详情模型 → 旧 JSON 形状」放成纯函数，三处取数不复制适配逻辑，
/// 也便于逐源单测。
///
/// 6 个内置源走「旧形状保真」分支；JS 自定源（`custom_js_<key>`）没有旧
/// `_xxxJson` 契约，走 [aiComicDetailJson] 的 JS 新形状（字段口径见
/// `_jsComicDetailJson`；127 §4.8 建议 + 127.5 落地记录）。
///
/// 依赖方向：只 import 纯数据类型 [online_comic_detail.dart] 与 `ai_sources.dart`；
/// 不 import 网络层 / `online_detail_info.dart`（后者会带入各源网络与 JS 运行时）。
library;

import 'package:picakeep/foundation/online_comic_detail.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';

import 'ai_js_sources.dart';
import 'ai_sources.dart';

/// AI 下载两处（`download_comic` 工具 / `ai_download_queue.startDownload`）支持的
/// 来源白名单：六个内置源（与 [aiSources] 一致）。
///
/// 125 号计划起 pixiv / komiic 也可入队；JS 自定义源**不在本静态集合**
/// （127 起搜索/详情已接入 JS 源；下载是否放行由下载工具/队列按源可用性另行
/// 判断，不靠这个固定 6 源集合）。
const Set<String> aiDownloadableSources = <String>{
  aiSourcePicacg,
  aiSourceJm,
  aiSourceEhentai,
  aiSourceNhentai,
  aiSourcePixiv,
  aiSourceKomiic,
};

/// AI 入参 id 归一：保留统一入口之前各工具的前缀剥离规则（大小写不敏感），
/// 并为 JS 自定源处理宿主写入的 target 包装。
///
/// 为什么需要：统一入口 `resolveDetailTargetId` 只认小写历史前缀
/// （`jm123` / `nhentai123`，不含 `nh`）；AI 入参历史上接受 `JM123` / `NH123` /
/// `nh123` / `Pixiv123`。先按旧规则剥前缀再交给统一入口，避免旧可成功的入参
/// 被判成 `invalidTarget`。
/// - `jm`：去 `^jm`；
/// - `nhentai`：去 `^nhentai`，再去 `^nh`；
/// - `pixiv`：去 `^pixiv`；
/// - JS 自定源（`custom_js_<key>`）：作品 id 由源自己解释——数字、带 `.` /
///   `/` / `:` 的编号，甚至完整 URL 都合法，**不能**套内置源的字符正则或前缀
///   剥离。这里只把宿主写入的 `js:custom_js_<key>:<id>` 包装剥回裸 id（同源
///   嵌套包装也剥）；包装里的源与入参不一致、或包装残缺时返回**空串**，交给
///   调用方给出可读失败 / 统一入口按 `invalidTarget` 拒绝。
///   控制字符（换行等）同样返回空串：JS id 允许任意可见字符（URL、路径分隔符、
///   冒号…），但不允许破坏工具结果 / 会话存档的单行文本。
///   为什么不用 `JsComicIdentity.comicIdOfTarget`：它只剥 `js:<任意>:<id>` 的
///   前缀、不校验包装里的源，`js:custom_js_other:123` 会被静默当成当前源的
///   123（串源）；`comicIdFor` 同源校验后才剥。
/// - 其它（picacg / ehentai / komiic）：只 trim，原样返回。
///
/// 空串保持空串（由调用方原有 `id is required` 校验或统一入口 `invalidTarget`
/// 处理）。与旧三处剥前缀的代码逐字同规则。
String normalizeAiDetailId(String sourceKey, String rawId) {
  final id = rawId.trim();
  if (isAiJsSourceKey(sourceKey)) {
    final jsId = JsComicIdentity.comicIdFor(sourceKey.trim(), id);
    if (jsId == null || RegExp(r'[\x00-\x1f\x7f]').hasMatch(jsId)) return '';
    return jsId;
  }
  switch (sourceKey) {
    case aiSourceJm:
      return id.replaceFirst(RegExp(r'^jm', caseSensitive: false), '');
    case aiSourceNhentai:
      return id
          .replaceFirst(RegExp(r'^nhentai', caseSensitive: false), '')
          .replaceFirst(RegExp(r'^nh', caseSensitive: false), '');
    case aiSourcePixiv:
      return id.replaceFirst(RegExp(r'^pixiv', caseSensitive: false), '');
    default:
      return id;
  }
}

/// 把 namespace 分桶的 tags 拍平成 `namespace:tag` 列表。
///
/// 与 `Gallery._generateTags()`（`eh_models.dart`）保持同一约定，
/// nhentai 的 `Map<String, List<String>>` tags 结构与 eh 相同，复用此函数。
List<String> flattenEhTags(Map<String, List<String>> tags) {
  final res = <String>[];
  tags.forEach((namespace, values) {
    for (final value in values) {
      res.add('$namespace:$value');
    }
  });
  return res;
}

/// 统一详情模型 `sourceExtras` 的容错读取：缺键 / 类型不符 → null（不抛）。
T? _extra<T>(OnlineComicDetail detail, String key) {
  final value = detail.sourceExtras[key];
  return value is T ? value : null;
}

/// 统一完整详情 → `get_comic_detail` 的 JSON（内置源逐源键集合/顺序/形态与 122
/// 前一致；JS 自定源走 [detail] 的 JS 新形状）。
///
/// 6 个内置源（[aiSources]）走旧形状；`custom_js_<key>` 走 `_jsComicDetailJson`
/// （127 新契约，无旧形状可保真）；其它未知 sourceKey 仍抛 [StateError]（调用方
/// 保证来自统一入口的成功结果，不会出现）。返回的 map 与其中的 `tags`/`author`
/// 列表都是可变副本：外层 map 之后会写 `cover_image_id`；绝不修改 [detail] 的
/// 不可变列表。
Map<String, Object?> aiComicDetailJson(OnlineComicDetail detail) {
  switch (detail.sourceKey) {
    case aiSourcePicacg:
      return {
        'source': aiSourcePicacg,
        'id': detail.id,
        'title': detail.title ?? '',
        'author': detail.author ?? '',
        'coverUrl': detail.coverUrl ?? '',
        'tags': List<String>.of(detail.tags),
        'description': detail.description ?? '',
        'pageCount': detail.pageCount ?? 0,
        'chapterCount': detail.chapterCount ?? 0,
        'updateTime': detail.updateTime ?? '',
        'likeCount': detail.likeCount ?? 0,
      };
    case aiSourceJm:
      return {
        'source': aiSourceJm,
        'id': detail.id,
        'title': detail.title ?? '',
        // 旧 JM 详情 author 是 `' / '` 分隔串（统一 author 是 `', '`），
        // 不能用 detail.author，必须从 authors 重建。
        'author': detail.authors.join(' / '),
        'coverUrl': detail.coverUrl ?? '',
        'tags': List<String>.of(detail.tags),
        'description': detail.description ?? '',
        'chapterCount': detail.chapterCount ?? 0,
        'likeCount': detail.likeCount ?? 0,
        'views': detail.viewCount ?? 0,
        'comments': detail.commentCount ?? 0,
      };
    case aiSourceEhentai:
      return {
        'source': aiSourceEhentai,
        'id': detail.id,
        'title': detail.title ?? '',
        // 旧 EH 详情 author 是 `List<String>`（artist 命名空间），tags 是
        // `namespace:tag`；统一 tags 是裸值口径，必须从原桶 tagCategories 重建。
        'author': List<String>.of(detail.authors),
        'uploader': detail.uploader ?? '',
        'coverUrl': detail.coverUrl ?? '',
        'tags': flattenEhTags(detail.tagCategories),
        'pageCount': detail.pageCount,
        'updateTime': detail.updateTime ?? '',
        'stars': detail.stars ?? 0,
      };
    case aiSourceNhentai:
      return {
        'source': aiSourceNhentai,
        'id': detail.id,
        'title': detail.title ?? '',
        'coverUrl': detail.coverUrl ?? '',
        'author': List<String>.of(detail.authors),
        'tags': flattenEhTags(detail.tagCategories),
        'pageCount': detail.pageCount ?? 0,
      };
    case aiSourcePixiv:
      final illustType = _extra<int>(detail, 'illustType') ?? 0;
      return {
        'source': aiSourcePixiv,
        'id': detail.id,
        'title': detail.title ?? '',
        'author': detail.author ?? '',
        'authorId': _extra<String>(detail, 'authorId') ?? '',
        'coverUrl': detail.coverUrl ?? '',
        'tags': List<String>.of(detail.tags),
        'description': detail.description ?? '',
        'pageCount': detail.pageCount ?? 0,
        'illustType': illustType,
        // 优先统一模型显式写好的 isUgoira；缺键时回退旧口径（illustType == 2）。
        'isUgoira': _extra<bool>(detail, 'isUgoira') ?? (illustType == 2),
        'likeCount': detail.likeCount ?? 0,
        'viewCount': detail.viewCount ?? 0,
        'width': _extra<int>(detail, 'width') ?? 0,
        'height': _extra<int>(detail, 'height') ?? 0,
        'updateTime': detail.updateTime ?? '',
      };
    case aiSourceKomiic:
      return {
        'source': aiSourceKomiic,
        'id': detail.id,
        'title': detail.title ?? '',
        'author': detail.authors.join(', '),
        'coverUrl': detail.coverUrl ?? '',
        'tags': List<String>.of(detail.tags),
        'description': detail.description ?? '',
        'status': detail.status ?? '',
        'year': detail.year ?? '',
        'chapterCount': detail.chapterCount ?? detail.chapters.length,
        'chapters': [
          for (final chapter in detail.chapters)
            {
              'id': chapter.id,
              'name': chapter.name,
              'isBook': chapter.isBook,
            },
        ],
        'views': detail.viewCount ?? 0,
        'favoriteCount': detail.favoriteCount ?? 0,
        'updateTime': detail.updateTime ?? '',
      };
    default:
      // 127：JS 自定源没有旧 JSON 契约，走新的 JS 形状；其它未知来源仍是
      // 调用方 bug（统一入口只放行内置 6 源与 JS 源）。
      if (isAiJsSourceKey(detail.sourceKey)) {
        return _jsComicDetailJson(detail);
      }
      throw StateError('aiComicDetailJson: 不支持的来源 ${detail.sourceKey}');
  }
}

/// JS 自定源详情 → AI JSON（127 新契约；字段口径见 127 计划 §4.8 建议与 §127.5）。
///
/// 与 `onlineComicDetailFromJs`（`online_detail_info.dart`）的映射一一对应，
/// 不重新从 raw 取数：
/// - `source` = 源 key（`custom_js_<key>`，保留大小写）；`id` = 源侧作品 id
///   （可能是完整 URL，原样输出，不截断）；
/// - `author` 沿用统一映射口径（`uploader ?? subTitle`），另单独给出 `subTitle`
///   与 `uploader`：JS 页面把 `subTitle` 当作者、`uploader` 单独展示，两者可能
///   同时有值，只输出 `author` 会丢掉一份；
/// - `tags` 用统一模型的拍平值（与搜索结果条目同一口径）；分桶 `tagCategories`
///   只在页面分组展示用，不重复输出（避免同一批标签在上下文里出现两遍）；
/// - `pageCount` = `maxPage`；`chapterCount` = 章节数；`chapters` 保序给出
///   `{id, name}`，源声明了章节分组时再带 `group`（`isBook` JS 恒 false，不输出）；
/// - `updateTime` / `publishTime`（`uploadTime`）是两个独立字段，null → `''`；
/// - `stars` 5 星制（null → 0，与 EH 同口径）；`likeCount` / `commentCount` null → 0；
/// - 不输出 `thumbnails`：它只是首批预览（完整列表要 `loadThumbnails` 续页），
///   AI 也只能看到 `include_cover` 那一张封面；`recommendation` 同样不在统一模型里。
///
/// 返回的 map 与 `tags`/`chapters` 列表都是可变副本（`_finish` 会往外层 map 写
/// `cover_image_id`），绝不修改 [detail] 的不可变列表。
Map<String, Object?> _jsComicDetailJson(OnlineComicDetail detail) => {
      'source': detail.sourceKey,
      'id': detail.id,
      'title': detail.title ?? '',
      'subTitle': detail.subTitle ?? '',
      'author': detail.author ?? '',
      'uploader': detail.uploader ?? '',
      'coverUrl': detail.coverUrl ?? '',
      'tags': List<String>.of(detail.tags),
      'description': detail.description ?? '',
      'pageCount': detail.pageCount ?? 0,
      'chapterCount': detail.chapterCount ?? detail.chapters.length,
      'chapters': [
        for (final chapter in detail.chapters)
          <String, Object?>{
            'id': chapter.id,
            'name': chapter.name,
            if (chapter.group != null) 'group': chapter.group,
          },
      ],
      'updateTime': detail.updateTime ?? '',
      'publishTime': detail.publishTime ?? '',
      'stars': detail.stars ?? 0,
      'likeCount': detail.likeCount ?? 0,
      'commentCount': detail.commentCount ?? 0,
    };
