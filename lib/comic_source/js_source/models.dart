// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// JS 源返回值的 Dart 模型。列表项直接复用 CustomComic：base_comic_codec.dart:27 的
// kind 分发只认内置源 + declarative + custom_ 前缀，新建 kind 会抛 ArgumentError。
// 字段一律容错（null / 数字 / 异构 Map 不抛错）。

import 'dart:convert';

import 'package:picakeep/network/base_comic.dart';

String _str(Object? v, [String fallback = '']) =>
    v == null ? fallback : '$v';

List<String> _strList(Object? v) =>
    v is List ? [for (final e in v) '$e'] : const <String>[];

/// 空串与 null 都视为「没有」。
String? _strOrNull(Object? v) => _str(v).isEmpty ? null : _str(v);

int? _intOrNull(Object? v) =>
    v is num ? v.toInt() : int.tryParse(_str(v).trim());

/// 容错解析一个浮点数（venera `ComicDetails.stars` 是 `double?`）。
///
/// 真实源里同一个字段出现过三种形态：`4.5`（number）、`4`（int）、
/// `"4.50"` / `"4.5 stars"`（字符串）。解析不了一律 null —— 星级只是展示，
/// 为脏数据抛错会把整页详情打掉。
///
/// 字符串额外剥掉一层 `"4.5 分"` 这类尾部单位：只取开头的数字段，
/// 取不到仍返回 null（不猜成 0，否则所有缺评分的作品都会显示 0.00 星）。
double? _doubleOrNull(Object? v) => parseJsStars(v);

/// JS 详情里的 `stars` → 0–5 星评分；解析不出或不在合理区间时返回 null。
///
/// 为什么单独导出成顶层纯函数：它不依赖引擎，测试可以直接构造输入验证
/// 「double / int / 字符串 / 缺失」四种形态，不必起 flutter_qjs。
double? parseJsStars(Object? raw) {
  if (raw == null) return null;
  final double? parsed;
  if (raw is num) {
    parsed = raw.toDouble();
  } else if (raw is bool) {
    return null;
  } else {
    // 只认开头那段数字（可带正负号与小数点）：venera 侧源普遍是纯数字字符串，
    // 个别源会带单位后缀，剥掉即可；'abc' / '' 取不到数字段 → null。
    final match = RegExp(r'^[+-]?(?:\d+(?:\.\d*)?|\.\d+)')
        .matchAsPrefix(_str(raw).trim());
    if (match == null) return null;
    parsed = double.tryParse(match.group(0)!);
  }
  // 评分口径是 5 星制（ehentai 的 10 分制在源侧已除以 2）。越界值当作
  // 「源写错了」而不是截断：截断成 5.00 会让用户以为真有满分评价。
  if (parsed == null || parsed.isNaN || parsed.isInfinite) return null;
  if (parsed < 0 || parsed > 5) return null;
  return parsed;
}

/// 取两个候选值中先出现的非空字符串（空串视为缺失）。
String _firstStr(Object? a, Object? b) =>
    _str(a).isNotEmpty ? _str(a) : _str(b);

/// `recommend` / `recommendation`：只保留 Map 项，键统一为字符串。
List<Map<String, dynamic>> _mapList(Object? v) {
  if (v is! List) return const [];
  return [
    for (final e in v)
      if (e is Map) {for (final entry in e.entries) _str(entry.key): entry.value},
  ];
}

/// JS 源的一条列表项 → 本仓的 [BaseComic]。
/// [prefixedSourceKey] 必须是 `custom_js_<源key>`（见 jsSourceKeyOf）。
BaseComic jsComicToBaseComic(Map<dynamic, dynamic> js,
    String prefixedSourceKey) => CustomComic(
      _str(js['title']),
      _firstStr(js['subTitle'], js['subtitle']),
      _str(js['cover']),
      _str(js['id']),
      _strList(js['tags']),
      _str(js['description']),
      prefixedSourceKey,
    );

/// 详情（对应 venera 的 ComicDetails）。
class JsComicDetail {
  const JsComicDetail({
    required this.id, required this.title, this.subTitle = '',
    this.cover = '', this.description = '',
    this.tags = const [], this.tagCategories = const {},
    this.chapters = const {}, this.chapterGroups = const {},
    this.maxPage, this.likesCount,
    this.commentCount, this.uploader, this.updateTime,
    this.uploadTime, this.stars,
    this.thumbnails,
    this.recommendation = const [],
  });

  final String id, title, subTitle, cover, description;
  final List<String> tags;
  /// 分组标签：分组名 → 标签列表（详情原始形态，UI 分组用）。
  final Map<String, List<String>> tagCategories;
  /// 章节 id → 章节标题，保持 JS 里的顺序（分组形态已展平，见 [chapterGroups]）。
  final Map<String, String> chapters;
  /// 章节分组：组名 → 章节 id 列表（保持源里的顺序）。
  /// 空表示源没有分组（平铺章节）。
  final Map<String, List<String>> chapterGroups;
  final int? maxPage, likesCount, commentCount;
  final String? uploader, updateTime;

  /// 上传时间（venera `ComicDetails.uploadTime`）。源给的原文串，不解析也不
  /// 归一成日期；空串在解析时已归一成 null。与 [updateTime] 是两个字段，
  /// 页面必须分开展示（源可能只给其中一个）。
  final String? uploadTime;

  /// 星级评分（venera `ComicDetails.stars`，5 星制）。null 表示源没给评分。
  /// 解析见 [parseJsStars]。
  final double? stars;

  /// 页面预览缩略图的 URL 列表（venera `ComicDetails.thumbnails`）。
  ///
  /// ## 与 venera 的对齐口径
  ///
  /// venera 的 `thumbnails` 是**纯 URL 字符串数组**，没有页码、没有裁切信息：
  /// 下标即页码（第 0 项 = 第 1 页）。`comic.loadInfo` 可以带一部分，剩下的由
  /// `comic.loadThumbnails(id, next)` 分页补齐（见 `JsRuntimeOps.thumbnails`）。
  ///
  /// ## 为什么这里是「一部分 + next」而不是完整列表
  ///
  /// 与 venera 同构：首次 `loadInfo` 往往只给前几张（省流量），滚动时再按
  /// `next` 游标续取。所以详情页拿到的 `thumbnails` 可能只是首批，完整列表
  /// 要配合 [JsThumbnailsPage.next] 一起用。
  ///
  /// null 表示源没给预览（**不渲染预览区**）；空列表表示源声明了但没有内容
  /// （渲染「暂无预览」）。两者语义不同，解析时不要把空列表归一成 null。
  final List<String>? thumbnails;

  final List<Map<String, dynamic>> recommendation;
}

/// 图片加载配置（对应 venera 的 ImageLoadingConfig）。
class JsImageLoadingConfig {
  const JsImageLoadingConfig({
    this.url, this.method, this.data, this.headers,
    this.onResponse, this.modifyImage, this.onLoadFailed,
  });

  /// 改写后的图片 URL；null 表示用原 URL。
  final String? url;
  final String? method;
  final Object? data;
  final Map<String, String>? headers;
  /// JS 脚本字符串（P1-1b 才执行）：响应处理与图片改写。
  final String? onResponse;
  final String? modifyImage;
  final String? onLoadFailed;
}

/// 从 JS 返回的 ImageLoadingConfig 构建 [JsImageLoadingConfig]；非 Map → null。
JsImageLoadingConfig? jsImageConfigFromMap(Object? js) {
  if (js is! Map) return null;
  final rawHeaders = js['headers'];
  final headers = <String, String>{};
  if (rawHeaders is Map) {
    rawHeaders.forEach((k, v) {
      if (v != null) headers[_str(k)] = _str(v);
    });
  }
  return JsImageLoadingConfig(
    url: _strOrNull(js['url']),
    method: _strOrNull(js['method']),
    data: js['data'],
    headers: headers.isEmpty ? null : headers,
    onResponse: _strOrNull(js['onResponse']),
    modifyImage: _strOrNull(js['modifyImage']),
    onLoadFailed: _strOrNull(js['onLoadFailed']),
  );
}

/// 从 JS 返回的 ComicDetails 构建 [JsComicDetail]。
///
/// 字段名以 doc/js_api.md 的 Types → ComicDetails 为准：
/// title / subtitle / subTitle / cover / description / tags / chapters /
/// recommend / commentCount / likesCount / uploader / updateTime / maxPage 等。
JsComicDetail jsDetailFromMap(Map<dynamic, dynamic> js, {String? fallbackId}) {
  final tagCategories = <String, List<String>>{};
  final tags = <String>[];
  final rawTags = js['tags'];
  if (rawTags is Map) {
    rawTags.forEach((k, v) {
      final group = _strList(v);
      if (group.isEmpty) return;
      tagCategories[_str(k)] = group;
      tags.addAll(group);
    });
  } else {
    tags.addAll(_strList(rawTags));
  }

  // venera 的 chapters 有两种形态：
  //   1) 平铺：{ chapterId: chapterTitle }
  //   2) 分组：{ 组名: { chapterId: chapterTitle } }
  // 实测 manhuagui 用分组形态（单话 / 单行本 / 番外篇）。
  // 必须展平成 chapterId→title，否则会把组名当成章节 id，
  // 导致 chapterImages(组名) 永远返回空、阅读器打不开。
  final chapters = <String, String>{};
  final chapterGroups = <String, List<String>>{};
  final rawChapters = js['chapters'];
  if (rawChapters is Map) {
    for (final entry in rawChapters.entries) {
      final outerKey = _str(entry.key);
      final value = entry.value;
      if (value is Map) {
        final ids = <String>[];
        for (final sub in value.entries) {
          final id = _str(sub.key);
          chapters[id] = _str(sub.value);
          ids.add(id);
        }
        if (ids.isNotEmpty) chapterGroups[outerKey] = ids;
      } else if (value != null) {
        chapters[outerKey] = _str(value);
      }
    }
  }

  return JsComicDetail(
    id: _firstStr(js['id'], fallbackId),
    title: _str(js['title']), cover: _str(js['cover']),
    subTitle: _firstStr(js['subtitle'], js['subTitle']),
    description: _str(js['description']),
    tags: tags,
    tagCategories: tagCategories,
    chapters: chapters,
    chapterGroups: chapterGroups,
    maxPage: _intOrNull(js['maxPage']),
    likesCount: _intOrNull(js['likesCount']),
    commentCount: _intOrNull(js['commentCount']),
    uploader: _strOrNull(js['uploader']), updateTime: _strOrNull(js['updateTime']),
    uploadTime: _strOrNull(js['uploadTime']),
    stars: _doubleOrNull(js['stars']),
    // 注意 `_strList` 会把非 List 归一成空列表；但 `thumbnails` 缺省与空列表
    // 语义不同（null = 源没给预览、不渲染预览区；空列表 = 声明了但没内容），
    // 所以这里只在键**存在**时才转成列表。
    thumbnails: js.containsKey('thumbnails') ? _strList(js['thumbnails']) : null,
    recommendation: _mapList(js['recommend'] ?? js['recommendation']),
  );
}

/// `comic.loadThumbnails(id, next)` 的一次返回（venera `parser.dart:1096`）。
///
/// venera 侧的形态是 `Res(List<String>, subData: next)`：
/// - `thumbnails`：这一批的缩略图 URL；
/// - `next`：下一页游标（字符串）；null 表示没有更多。
///
/// 与 `loadInfo` 自带的 [JsComicDetail.thumbnails] 合起来才是完整列表：
/// 首批取自 `loadInfo`，之后每次带上一页的 `next` 续取。
class JsThumbnailsPage {
  const JsThumbnailsPage({required this.thumbnails, this.next});
  final List<String> thumbnails;
  final String? next;
}

/// 把 venera 的「隐藏链接」标记从章节标题里剥掉，只留下方括号内的显示文本。
///
/// 源的章节值可能是 `第1话[点击跳转](https://...?onClick)` 这种 Markdown 片段：
/// 方括号里是**显示文本**，括号里是**跳转地址**外加 `onClick` 标记。原样显示
/// 会把整条 URL 塞进章节格子（实测能占满一行并被省略号截断，用户看到的是
/// 一串看不懂的地址）。
///
/// 只处理成对形式 `[文本](地址)`；格式不完整时原样返回，绝不吞内容。
///
/// 为什么放在模型层而不是各页面各写一份：详情页的章节格子、下载队列里落库的
/// 章节名、阅读器里的章节标题用的是同一批 `chapters` 值，剥法一旦分叉，用户会
/// 在三个地方看到三种标题。
String stripJsHiddenLinks(String raw) {
  if (!raw.contains('](') || !raw.contains('[')) return raw.trim();
  final buffer = StringBuffer();
  var index = 0;
  while (index < raw.length) {
    final open = raw.indexOf('[', index);
    if (open < 0) {
      buffer.write(raw.substring(index));
      break;
    }
    final close = raw.indexOf('](', open);
    if (close < 0) {
      buffer.write(raw.substring(index));
      break;
    }
    final end = raw.indexOf(')', close);
    if (end < 0) {
      buffer.write(raw.substring(index));
      break;
    }
    buffer
      ..write(raw.substring(index, open))
      ..write(raw.substring(open + 1, close));
    index = end + 1;
  }
  return buffer.toString().trim();
}

/// 章节在**下载 / 阅读列表**里的显示名：剥掉隐藏链接，仍为空时退回序号。
///
/// 为什么空标题不用「未命名章节」：同一本书里所有空标题章节会看起来完全一样，
/// 用户无法区分要下/读哪一个；用序号命名至少可以「点第几个」。
/// [oneBasedIndex] 是章节在 `chapters` 里的 1-based 序号。
String jsChapterDisplayName(String raw, int oneBasedIndex) {
  final text = stripJsHiddenLinks(raw);
  return text.isEmpty ? '第 $oneBasedIndex 话' : text;
}

/// 源声明的账号能力（对应 venera 的 `account` 对象）。
///
/// ## 为什么只存「元信息」
///
/// `account` 里的 `checkStatus` / `onLoginSuccess` / `validate` 都是 **JS 函数**，
/// flutter_qjs 把它们转成 `_JSFunction` 后无法 JSON 序列化 —— 塞进安装索引会让
/// `saveIndex` 直接抛错、整个源装不上。所以这里只留「有没有这个能力 + 结构性
/// 数据（URL、字段名）」，函数本体一律在运行期按固定路径用 `callPath` 调回源里。
///
/// 登录方式可以同时存在（如 ehentai 既有 `loginWithWebview` 也有
/// `loginWithCookies`），也可以只有一种（nhentai 只有网页登录）。
class JsAccountCapability {
  const JsAccountCapability({
    this.hasLogin = false,
    this.webviewUrl,
    this.hasWebviewCheckStatus = false,
    this.hasWebviewOnLoginSuccess = false,
    this.cookieFields = const <String>[],
    this.hasCookieValidate = false,
    this.registerWebsite,
    this.observed = true,
    this.unavailableReason,
    this.canRetry = true,
  }) : _unknown = false;

  /// 源声明了 `account.login(username, password)`（账密登录）。
  final bool hasLogin;

  /// 探测**失败**时的病因（用户可见的中文句子）；`observed == true` 时恒为 null。
  ///
  /// ## 为什么这句文案不由探测层或登录页自己拼
  ///
  /// 同一个「引擎取不到」在探索、搜索、详情、登录四处出现，各写各的就会让同一个坏源
  /// 在不同页面给出不同说法（用户会以为是两个不同的毛病）。文案的唯一出口是
  /// `load_outcome.dart` 的 `jsRuntimeFailureMessage`（原因 + 出路一整句），
  /// 这里**只做携带**：探测层把它的输出原样装进来，登录页原样显示，谁都不改写。
  ///
  /// ## 为什么必须和 [canRetry] 一起带
  ///
  /// 只有病因、没有「能不能重试」这一位时，UI 只能一律给「重试」——对「源没装」
  /// 「语法超出引擎」这类确定性缺失，重试一万次也不会变，等于给了一条死路。
  /// 见 `jsRuntimeOutcomeCanRetry`。
  final String? unavailableReason;

  /// 病因是否**可以重试**（false = 确定性缺失：没装 / 源文件缺失 / 语法不兼容 /
  /// 设置声明不一致）。
  ///
  /// 默认 true：`observed == true`（探到了真实声明）时这个字段没有意义，而「未知」
  /// 与「暂时性失败」都应当保留重试这条路，缺省值取更安全的那个。
  final bool canRetry;

  /// 这份能力是**读源实际声明**得到的（true），还是探测失败时由调用方按老行为
  /// 推断出来的（false，见 [maybe]）。
  ///
  /// 为什么必须区分：登录页要判断「账密表单和网页登录入口各该不该显示」，而这
  /// 件事只有源自己的 `account` 对象说了算。老版本装的源索引里没有安装期登记的
  /// 账号元信息，调用方过去只能猜「有账密登录」，于是只声明网页登录的源也会弹出
  /// 账密表单。现在改走运行期探测把真实声明补上，但探测会失败（引擎起不来 /
  /// 源初始化抛错），那时必须能区分「探测说没有」与「根本不知道」——否则一次
  /// 探测失败就会把老源的账密入口也一起藏掉，比原来的问题更糟。
  ///
  /// 只在**选择登录入口**时用它（`AccountConfig.supportsPasswordLogin` /
  /// `webviewLoginUrl` / `onLogin` 的推断）。账号页的副标题只说「网页登录」这类
  /// 不需要判真假的话，不依赖它。
  final bool observed;

  /// 探测失败时的**保守估计**（[observed] == false）——只有这种构造方式会造出
  /// `observed == false` 的实例。
  ///
  /// 取值优先照顾「入口能点」：老版本行为就是账密表单，所以一律当作有账密登录，
  /// 这样一次探测失败不会把老源的登录入口整个藏掉；用户填完点提交会得到明确原因
  /// （「该源不支持账号密码登录，请改用网页登录」），而不是根本找不到入口。
  ///
  /// 为什么不猜网页登录 URL：URL 只有源自己说了算，猜不出来；空 URL 开网页只会
  /// 白屏，比不给入口更糟。
  ///
  /// [declaresAccount] 取 `JsSourceRecord.declaredCapabilities` 里有没有
  /// `account`。目前它只用于日志与将来扩展；保留参数是为了让「该源到底有没有
  /// 账号对象」这一已知事实不被丢掉。
  ///
  /// [unavailableReason] / [canRetry] 是本次探测失败的真实病因与能否重试，
  /// **原样来自归因层**（`jsRuntimeFailureMessage` / `jsRuntimeOutcomeCanRetry`）；
  /// 不传时退化成原来的「只知道读不到」，登录页据此回退到通用兜底文案。
  factory JsAccountCapability.maybe({
    required bool declaresAccount,
    String? unavailableReason,
    bool canRetry = true,
  }) =>
      JsAccountCapability(
        hasLogin: declaresAccount,
        observed: false,
        unavailableReason: unavailableReason,
        canRetry: canRetry,
      );

  /// 「完全未知」——**探测还没跑过 or 探测彻底失败**，连「有没有 account 对象」
  /// 都不知道。
  ///
  /// 与 [maybe] 的区别：`maybe` 至少知道源有没有声明 `account`（`declaresAccount`
  /// 来自索引里的能力位），所以能猜「大概有账密登录」；本构造连这个都不知道
  /// （索引里连 `capabilities` 都没有），此时**任何登录入口都不该显示**——给一个
  /// 猜出来的入口，用户点进去大概率撞「该源不支持此登录方式」。
  const JsAccountCapability.unknown()
      : hasLogin = false,
        webviewUrl = null,
        hasWebviewCheckStatus = false,
        hasWebviewOnLoginSuccess = false,
        cookieFields = const <String>[],
        hasCookieValidate = false,
        registerWebsite = null,
        observed = false,
        // 「什么都不知道」是暂态（可能只是还没探过）：不给确定性结论，保留重试。
        unavailableReason = null,
        canRetry = true,
        _unknown = true;

  /// 「已登录但拿不到账号资料」——网页登录成功后 CookieJar 里有凭据，但源没有
  /// 实现能读账号信息的入口，拿不到昵称/头像这类展示数据。
  ///
  /// ## 为什么 `hasLogin` 是 false、`isEmpty` 也是 true
  ///
  /// 本类描述的始终是**「源声明了哪些登录方式」**，不是「当前登没登录」。
  /// 源登录成功与否由 `ComicSource.isLoggedIn`（看 `data['token']` / 源侧
  /// `isLogged()`）判定，两者不要混。
  ///
  /// 所以这里表达的是：**源的声明里没有任何可用的登录方式**（`isEmpty == true`），
  /// 但能力是**真的探过**的（`observed == true`，而不是 `unknown` 那种「不知道」）。
  /// 账号页据此显示「已登录 + 退出登录」，同时不画「去登录」入口。
  const JsAccountCapability.loggedInWithoutProfile()
      : hasLogin = false,
        webviewUrl = null,
        hasWebviewCheckStatus = false,
        hasWebviewOnLoginSuccess = false,
        cookieFields = const <String>[],
        hasCookieValidate = false,
        registerWebsite = null,
        observed = true,
        // 已登录且探过：没有「失败原因」可言，两个字段都取中性值。
        unavailableReason = null,
        canRetry = true,
        _unknown = false;

  /// 是否是 [JsAccountCapability.unknown] 造出来的「什么都不知道」实例。
  bool get isUnknown => _unknown;

  final bool _unknown;

  /// 有没有可展示的账号资料（昵称/头像）。网页登录后源可能不实现 `account.info`，
  /// 此时只有「已登录」这一个事实，没有资料可画。
  bool get hasProfile =>
      observed && (hasLogin || (webviewUrl ?? '').isNotEmpty || cookieFields.isNotEmpty);

  /// 源声明了 `account.loginWithWebview` 时的登录页 URL。
  ///
  /// 为空表示「声明了该能力但没写 url」——调用方应视作不可用，而不是拿空串去开网页。
  final String? webviewUrl;

  /// 是否声明了 `account.loginWithWebview.checkStatus`（判断当前网页是否已登录成功）。
  final bool hasWebviewCheckStatus;

  /// 是否声明了 `account.loginWithWebview.onLoginSuccess`（登录成功后的登录后处理，
  /// 例如 ehentai 把论坛 cookie 复制到 exhentai 域）。
  final bool hasWebviewOnLoginSuccess;

  /// `account.loginWithCookies.fields` 的字段名列表（如 EH 的四个 cookie 名）。
  ///
  /// 仅供将来做「粘贴 cookie 登录」与管理界面展示；本轮不实现该登录方式。
  final List<String> cookieFields;

  /// 是否声明了 `account.loginWithCookies.validate`。
  final bool hasCookieValidate;

  /// `account.registerWebsite`：注册页 URL，登录页据此显示「去注册」入口。
  final String? registerWebsite;

  /// 是否至少有一种可用的登录方式（账密 / 网页）。
  ///
  /// ⚠️ 只覆盖这两种：判断「这个源**能不能登录**」（网络收藏入口的可见性等）
  /// 请用 [canLoginAnything]，它多算了 Cookie 登录。
  bool get supportsLogin =>
      hasLogin || (webviewUrl != null && webviewUrl!.isNotEmpty);

  /// 是否有 cookie 登录声明（`fields` 或 `validate` 任一存在）。
  bool get hasCookies => cookieFields.isNotEmpty || hasCookieValidate;

  /// 是否**至少有一种**可用的登录方式（账密 / 网页 / Cookie）。
  ///
  /// ## 为什么 [supportsLogin] 不够
  ///
  /// [supportsLogin] 只算账密与网页两种，**漏了 Cookie 登录**
  /// （`account.loginWithCookies`）。venera 的源 API 允许一个源只声明 Cookie 登录
  /// （ehentai 的站点凭据就是 `ipb_member_id` / `ipb_pass_hash` 这几个 Cookie），
  /// 这种源用 [supportsLogin] 会被判成「不能登录」——而它其实能登录，只是方式不同。
  /// 网络收藏入口的可见性必须用本判据，否则会把这类源的收藏入口误藏。
  ///
  /// ## 为什么 `webviewUrl` 要判空串
  ///
  /// 声明了 `loginWithWebview` 却没写 `url` 时打不开任何网页，视作不可用（空 URL
  /// 开网页只会白屏，比不给入口更糟）。[isEmpty] 只判 `webviewUrl == null`：那是
  /// **持久化口径**（[tryParse] 与安装期读取会先把空串归一成 null），运行期直接
  /// 构造的实例不一定归一过，这里必须自己挡。
  ///
  /// [registerWebsite] 不算登录方式——它只是「去注册」的链接，不是凭据。
  bool get canLoginAnything =>
      hasLogin || (webviewUrl != null && webviewUrl!.isNotEmpty) || hasCookies;

  bool get isEmpty =>
      !hasLogin && webviewUrl == null && !hasCookies && registerWebsite == null;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'hasLogin': hasLogin,
        if (webviewUrl != null) 'webviewUrl': webviewUrl,
        if (hasWebviewCheckStatus) 'hasWebviewCheckStatus': true,
        if (hasWebviewOnLoginSuccess) 'hasWebviewOnLoginSuccess': true,
        if (cookieFields.isNotEmpty) 'cookieFields': cookieFields,
        if (hasCookieValidate) 'hasCookieValidate': true,
        if (registerWebsite != null) 'registerWebsite': registerWebsite,
      };

  /// 从容错解析：索引里这条缺失或损坏时返回 null（调用方当作「源没声明账号能力」）。
  static JsAccountCapability? tryParse(Object? raw) {
    if (raw is! Map) return null;
    String? text(Object? value) {
      final s = value == null ? '' : '$value'.trim();
      return s.isEmpty ? null : s;
    }

    final fields = raw['cookieFields'];
    return JsAccountCapability(
      hasLogin: raw['hasLogin'] == true,
      webviewUrl: text(raw['webviewUrl']),
      hasWebviewCheckStatus: raw['hasWebviewCheckStatus'] == true,
      hasWebviewOnLoginSuccess: raw['hasWebviewOnLoginSuccess'] == true,
      cookieFields: fields is List ? [for (final f in fields) '$f'] : const [],
      hasCookieValidate: raw['hasCookieValidate'] == true,
      registerWebsite: text(raw['registerWebsite']),
    );
  }
}

/// JS 源声明的探索页（安装期 / 老索引补齐期从源里读出的**静态结构**）。
///
/// ## 为什么只存 `title` / `type`，不存 `load`
///
/// `load` / `loadNext` 是 JS 函数，`flutter_qjs` 会把它们转成 `_JSFunction`，
/// `jsonEncode` 无法序列化 —— 塞进安装索引会让 `saveIndex` 直接抛错（[JsAccountCapability]
/// 的注释记录过同一类坑）。所以安装期只登记静态结构；运行期按 index 用
/// `globalThis.__jsSource.explore[i]` 现取现调。
///
/// ## 为什么 `type` 保留 JS 侧原始字符串
///
/// venera 的 Dart 侧枚举叫 `singlePageWithMultiPart`，但 38 个真实源里 JS 侧同时
/// 出现过 `multiPartPage` 与 `singlePageWithMultiPart` 两种写法（**语义还不一样**：
/// 前者返回 `[{title, comics}]` 数组，后者返回 `{title: comics}` 字典）。
/// 因此这里不做名称归一，由适配器按原始字符串分派，避免把两种返回形态抹平。
class JsExplorePageRecord {
  const JsExplorePageRecord({required this.title, required this.type});

  /// 页面标题（venera 用作标识符，但这里只作展示；入口 ID 用 index 保证稳定）。
  final String title;

  /// JS 侧原始类型字符串，取值见 [knownTypes]。
  final String type;

  /// `multiPartPage`：`load(null)` 返回 `[{title, comics, viewMore?}]` 数组。
  static const String typeMultiPartPage = 'multiPartPage';

  /// `singlePageWithMultiPart`：`load(null)` 返回 `{title: comics[]}` 字典。
  static const String typeSinglePageWithMultiPart = 'singlePageWithMultiPart';

  /// `multiPageComicList`：`load(page)`（或 `loadNext(next)`）返回
  /// `{comics, maxPage?}` / `{comics, next?}`。
  static const String typeMultiPageComicList = 'multiPageComicList';

  /// `mixed`：首页返回 `{data: [...], maxPage?}`（数组里既有分区也有裸列表），
  /// 后续页继续返回列表。
  static const String typeMixed = 'mixed';

  static const Set<String> knownTypes = <String>{
    typeMultiPartPage,
    typeSinglePageWithMultiPart,
    typeMultiPageComicList,
    typeMixed,
  };

  /// 是否是可解析的已知类型；未知类型的页不建入口（适配器无法分派它）。
  bool get isKnownType => knownTypes.contains(type);

  Map<String, dynamic> toJson() => <String, dynamic>{
        'title': title,
        'type': type,
      };

  /// 解析索引里的一条；**未知 type 或结构损坏返回 null**（单条坏不能毁掉索引）。
  ///
  /// 未知 type 不保留：适配器无法分派它，留着只会在运行期抛错。
  static JsExplorePageRecord? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final rawType = raw['type'];
    if (rawType is! String) return null;
    final type = rawType.trim();
    if (!knownTypes.contains(type)) return null;
    final rawTitle = raw['title'];
    return JsExplorePageRecord(
      title: rawTitle is String ? rawTitle.trim() : '',
      type: type,
    );
  }

  /// 解析安装期探针的返回值（`[{title, type}]`）。
  ///
  /// 探针会为源里非对象项返回 `null`，这里一并过滤；未知 type 丢弃。
  static List<JsExplorePageRecord> parseProbe(Object? raw) {
    if (raw is! List) return const <JsExplorePageRecord>[];
    final pages = <JsExplorePageRecord>[];
    for (final item in raw) {
      final parsed = tryParse(item);
      if (parsed != null) pages.add(parsed);
    }
    return pages;
  }

  /// 解析索引里的数组；**缺字段返回 null**（老索引没有这个字段，结构未知）。
  ///
  /// 与「空数组」的区别是本设计的关键：
  /// - `null`：老版本装的源，索引里没有 `explorePages`，结构未知；
  /// - `[]`：明确探测/解析过，源没有可用的 `explore` 页。
  static List<JsExplorePageRecord>? tryParseList(Object? raw) {
    if (raw is! List) return null;
    final pages = <JsExplorePageRecord>[];
    for (final item in raw) {
      final parsed = tryParse(item);
      if (parsed != null) pages.add(parsed);
    }
    return pages;
  }

  @override
  String toString() => 'JsExplorePageRecord($type, $title)';
}

/// 分类目录里的一个**可点击条目**（venera `category.parts[].categories[i]`）。
///
/// [label] 只是界面文案；[category] / [param] 才是
/// `categoryComics.load(category, param, options, page)` 的前两个实参。
///
/// 为什么三者分开存：
/// - 旧式源写 `categories: ["恋爱"]` + `categoryParams: ["lianai"]`，此时
///   category 是「恋爱」、param 是「lianai」；
/// - 新式源（hcomic / kavita / manga_dex 一类）写
///   `{label, target: {page:'category', attributes:{category, param}}}`，
///   category/param 藏在 target 里，label 与请求值可以不同；
/// - 只有把「展示」与「请求」分开，翻译过的标签才不会把请求值也改掉
///   （EH 标签目录的注释记录过同一类坑）。
class JsCategoryItem {
  const JsCategoryItem({
    required this.label,
    required this.category,
    this.param,
  });

  final String label;

  /// `categoryComics.load` 的第 1 个实参。
  final String category;

  /// `categoryComics.load` 的第 2 个实参；没有就是 null。
  ///
  /// 缺省来源按 venera 契约依次是 `categoryParams[i]` → `groupParam` →
  /// 新式条目的 `target.attributes.param`。
  final String? param;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'label': label,
        'category': category,
        if (param != null) 'param': param,
      };

  /// 从索引 JSON 或安装期探针结果解析；两者形态一致。
  static JsCategoryItem? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final label = raw['label'];
    final category = raw['category'];
    final param = raw['param'];
    final safeLabel = label is String ? label : '';
    final safeCategory = category is String ? category : '';
    if (safeLabel.isEmpty && safeCategory.isEmpty) return null;
    return JsCategoryItem(
      label: safeLabel.isEmpty ? safeCategory : safeLabel,
      category: safeCategory.isEmpty ? safeLabel : safeCategory,
      // 空串是合法 param（个别源用 `categoryParams: [""]` 表示「不限」）：
      // 与「没有 param（null）」语义不同，不能在这里收窄掉。
      param: param is String ? param : null,
    );
  }

  @override
  String toString() => 'JsCategoryItem($label → $category/$param)';
}

/// 分类目录的一个分组（venera `category.parts[i]`）。
class JsCategoryPart {
  const JsCategoryPart({
    this.name = '',
    this.type = typeFixed,
    this.itemType = itemTypeCategory,
    this.randomNumber,
    this.items = const <JsCategoryItem>[],
    this.isDynamic = false,
    this.incomplete = false,
  });

  static const String typeFixed = 'fixed';
  static const String typeRandom = 'random';
  static const String typeDynamic = 'dynamic';
  static const String itemTypeCategory = 'category';
  static const String itemTypeSearch = 'search';

  /// 分组标题（面板上的分组名，如「类型」）。
  final String name;

  /// `fixed` / `random` / `dynamic`（保留源里的原始写法）。
  final String type;

  /// `category`（走 `categoryComics.load`）或 `search`（走 `search.load`）。
  final String itemType;

  /// `type: "random"` 时同时展示多少个；源没写或非法时为 null。
  final int? randomNumber;

  /// 已解析出来的条目（`dynamic` 分组在索引里是空列表，运行期现算）。
  final List<JsCategoryItem> items;

  /// 分组用 `loader` 函数动态生成条目：函数本体不能进索引，只能运行期现调。
  ///
  /// 名字不叫 `dynamic`：在类作用域里同名字段会遮蔽 `dynamic` 类型，导致本类里
  /// 所有 `Map<String, dynamic>` 都被解析成「dynamic 不是类型」。
  final bool isDynamic;

  /// 静态解析时没看懂 `categories`（例如 `Object.values(...)` 表达式）。
  ///
  /// 需要运行期补探才能拿到条目；[JsCategoryDeclaration.needsProbe] 由它汇总。
  final bool incomplete;

  bool get isRandom => type == typeRandom;
  bool get isSearchType => itemType == itemTypeSearch;

  /// 展示用的标题；源没写名时回落到「分类」。
  String get displayName => name.trim().isEmpty ? '分类' : name.trim();

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'type': type,
        'itemType': itemType,
        if (randomNumber != null) 'randomNumber': randomNumber,
        if (isDynamic) 'dynamic': true,
        if (incomplete) 'incomplete': true,
        if (items.isNotEmpty)
          'items': <Map<String, dynamic>>[
            for (final item in items) item.toJson(),
          ],
      };

  static JsCategoryPart? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name'];
    final type = raw['type'];
    final itemType = raw['itemType'];
    final randomNumber = raw['randomNumber'];
    final items = <JsCategoryItem>[];
    final rawItems = raw['items'];
    if (rawItems is List) {
      for (final item in rawItems) {
        final parsed = JsCategoryItem.tryParse(item);
        if (parsed != null) items.add(parsed);
      }
    }
    return JsCategoryPart(
      name: name is String ? name.trim() : '',
      type: type is String && type.trim().isNotEmpty ? type.trim() : typeFixed,
      itemType: itemType is String && itemType.trim().isNotEmpty
          ? itemType.trim()
          : itemTypeCategory,
      randomNumber: _intOrNull(randomNumber),
      items: items,
      isDynamic: raw['dynamic'] == true,
      incomplete: raw['incomplete'] == true,
    );
  }
}

/// 安装期探测 `comic.enableTagsTranslate` 时用的 eval name。
///
/// 公开常量：测试用假引擎按 name 分派，改名会让「这次 eval 走的是翻译声明
/// 探测还是能力调用」的断言立刻失败。
const String tagsTranslateProbeEvalName = '<probe tags translate>';

/// 生成「读取 `comic.enableTagsTranslate`」的 JS 表达式（安装期用）。
///
/// venera 侧的取值是 `_getValue("comic.enableTagsTranslate") ?? false`，即**只认
/// 严格 true**；这里在 JS 侧就归一成布尔，Dart 侧拿到的一定是 `bool`。
/// `comic` 本身可能是 getter、`null` 或者被源整段重写，整段用 try 包住，
/// 访问失败一律按 false（不翻译，显示原文）——这是最安全的缺省。
///
/// 纯字符串常量拼接、不依赖引擎，测试可直接断言脚本里的关键片段。
String buildTagsTranslateProbeScript() => '(() => {'
    ' try {'
    '  const src = globalThis.__jsSource;'
    '  const comic = src && src.comic;'
    '  if (!comic || typeof comic !== "object") return false;'
    '  return comic.enableTagsTranslate === true;'
    ' } catch (e) { return false; }'
    ' })()';

/// 一个分类选项值（`"value-label"` 里的两半）。
class JsCategoryOptionValue {
  const JsCategoryOptionValue({required this.value, required this.label});

  /// 传给源的原始值。允许空串：真实源用 `"-全部"` 表示「不限」，值就是空串。
  final String value;

  /// 界面展示文案。
  final String label;

  /// 按**第一个** `-` 切分 `"值-显示文本"`。
  ///
  /// 显示文本里出现 `-` 很常见（`"Popular - Today"`），所以只能切第一个；
  /// venera 的 parser 也是这么切的（`search_option_list.dart` 顶部有取证）。
  static (String value, String label)? splitRaw(String raw) {
    final text = raw.trim();
    final dash = text.indexOf('-');
    if (dash < 0) return null;
    return (text.substring(0, dash), text.substring(dash + 1));
  }

  Map<String, dynamic> toJson() =>
      <String, dynamic>{'value': value, 'label': label};

  static JsCategoryOptionValue? tryParse(Object? raw) {
    if (raw is Map) {
      final value = raw['value'];
      final label = raw['label'];
      return JsCategoryOptionValue(
        value: value is String ? value : '',
        label: label is String ? label : (value is String ? value : ''),
      );
    }
    if (raw is String) {
      final split = splitRaw(raw);
      if (split == null) return null;
      return JsCategoryOptionValue(value: split.$1, label: split.$2);
    }
    return null;
  }

  @override
  String toString() => 'JsCategoryOptionValue($value, $label)';
}

/// 分类结果页的一排筛选选项（venera `categoryComics.optionList[i]`）。
///
/// 形态与搜索选项完全一致（真实源的声明也复用同一套解析），但分类这边只
/// **保留展示所需的三样东西**：类型、可选值、默认值。真正的请求参数由
/// [defaultForLoad] 按 venera 的 `string[]` 口径编出来。
class JsCategoryOptionGroup {
  const JsCategoryOptionGroup({
    this.label = '',
    this.type = selectType,
    required this.options,
    this.defaultValue,
  });

  static const String selectType = 'select';
  static const String multiSelectType = 'multi-select';
  static const String dropdownType = 'dropdown';

  final String label;

  /// `select` / `multi-select` / `dropdown`；源写错或缺省按 select。
  final String type;

  /// 有序的「值 → 显示文本」。
  final List<JsCategoryOptionValue> options;

  /// 源声明的默认值：select/dropdown 是字符串，multi-select 是字符串数组。
  final Object? defaultValue;

  bool get isMultiSelect => type == multiSelectType;
  bool get isDropdown => type == dropdownType;
  bool get isEmpty => options.isEmpty;

  String? get firstValue => options.isEmpty ? null : options.first.value;

  bool hasValue(String value) => options.any((item) => item.value == value);

  /// [defaultValue] 里仍然存在于 [options] 的键（多选保持声明顺序）。
  ///
  /// 必须过滤：源改过 options 后，旧的默认值可能已经不存在；把它发给源会
  /// 让源按未知值处理（有的回落全量、有的直接报错）。
  List<String> get validDefaultValues {
    final raw = defaultValue;
    final candidates = switch (raw) {
      final String text => text.isEmpty ? const <String>[] : <String>[text],
      final List list => <String>[
          for (final item in list)
            if (item is String && item.isNotEmpty) item,
        ],
      _ => const <String>[],
    };
    return <String>[
      for (final value in candidates)
        if (hasValue(value)) value,
    ];
  }

  /// 描述符里的默认选项 ID（结果页用它初始化选项条）。
  String? get defaultOptionId {
    final valid = validDefaultValues;
    if (!isMultiSelect && valid.isNotEmpty) return valid.first;
    return firstValue;
  }

  /// 转成 venera `categoryComics.load` 的 `options` 数组里的一项。
  ///
  /// 口径与搜索一致（`search_option_list.dart` 的 `buildJsSearchArguments`）：
  /// - `select`：默认值 → 第一项（值可能是空串，源普遍用 `if (x)`/`||` 判不限）；
  /// - `multi-select`：JSON 数组字符串（源侧 `JSON.parse(options[i])`）；
  /// - `dropdown`：「不限」必须是真正的 null，不能用 `''` 或 `'null'`。
  Object? defaultForLoad() {
    if (isMultiSelect) return jsonEncode(validDefaultValues);
    if (isDropdown) {
      final valid = validDefaultValues;
      if (valid.isNotEmpty) return valid.first;
      final first = firstValue;
      return (first == null || first.isEmpty) ? null : first;
    }
    final valid = validDefaultValues;
    if (valid.isNotEmpty) return valid.first;
    return firstValue ?? '';
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        if (label.isNotEmpty) 'label': label,
        'type': type,
        'options': <Map<String, dynamic>>[
          for (final option in options) option.toJson(),
        ],
        if (defaultValue != null)
          'default': switch (defaultValue) {
            final List list => <String>[for (final item in list) '$item'],
            _ => '$defaultValue',
          },
      };

  /// 从索引 JSON 解析（options 已是 `{value,label}` 对象）。
  static JsCategoryOptionGroup? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final options = _parseOptionValues(raw['options']);
    if (options.isEmpty) return null;
    return JsCategoryOptionGroup(
      label: raw['label'] is String ? (raw['label'] as String).trim() : '',
      type: _parseGroupType(raw['type']),
      options: options,
      defaultValue: _parseDefault(raw['default']),
    );
  }

  /// 从安装期/运行期探针返回的**原始 JS 结构**解析。
  ///
  /// 与 [tryParse] 的区别只在 `options`：探针里每个元素是 `"值-文本"` 字符串
  /// （或者 `{值: 文本}` 对象，少数源这么写），这里统一转成有序值对象。
  static JsCategoryOptionGroup? fromRawJs(Object? raw) {
    if (raw is! Map) return null;
    final options = _parseOptionValues(raw['options']);
    if (options.isEmpty) {
      // 源把 optionList 做成动态函数（optionLoader）时没有静态值：返回一个
      // 空组只会让描述符画出没有 chip 的标题，直接丢弃。
      return null;
    }
    return JsCategoryOptionGroup(
      label: raw['label'] is String ? (raw['label'] as String).trim() : '',
      type: _parseGroupType(raw['type']),
      options: options,
      defaultValue: _parseDefault(raw['default']),
    );
  }

  static List<JsCategoryOptionValue> _parseOptionValues(Object? raw) {
    final out = <JsCategoryOptionValue>[];
    if (raw is List) {
      for (final item in raw) {
        final parsed = JsCategoryOptionValue.tryParse(item);
        if (parsed != null) out.add(parsed);
      }
    } else if (raw is Map) {
      // 宽容：个别源写成 { 值: 显示文本 } 的对象。
      for (final entry in raw.entries) {
        out.add(JsCategoryOptionValue(
          value: '${entry.key}',
          label: entry.value == null ? '${entry.key}' : '${entry.value}',
        ));
      }
    }
    return out;
  }

  static String _parseGroupType(Object? raw) {
    final text = raw is String ? raw.trim() : '';
    return switch (text) {
      multiSelectType => multiSelectType,
      dropdownType => dropdownType,
      // 缺省与未知都按 select：venera 的 parser 同样 `element['type'] ?? 'select'`。
      _ => selectType,
    };
  }

  static Object? _parseDefault(Object? raw) {
    if (raw is String) return raw;
    if (raw is List) {
      return <String>[
        for (final item in raw)
          if (item != null) '$item',
      ];
    }
    return null;
  }
}

/// JS 源声明的分类目录结构（venera `category` + `categoryComics` 的静态部分）。
///
/// ## 三态语义（与 `explorePages` 一致，但语义更强）
///
/// - 索引里**没有**这个字段 → `null`：老索引/安装期探测失败，结构未知。若源
///   能力位声明了 `category`，注册时给一个占位「分类」页签，首次打开时用引擎
///   补探并写回索引；
/// - 字段存在但 [producesEntries] 为 false：明确没有可用分类（不建页签）；
/// - 字段存在且有内容：按 [parts] / [hasRanking] 建页签。
///
/// ## 为什么不存 `load` / `loader` 函数
///
/// 与 [JsExplorePageRecord] 同因：flutter_qjs 把函数转成 `_JSFunction`，
/// `jsonEncode` 会直接抛错 —— 装源时把整个 `category` 读回来会让源装不上。
/// 这里只留静态结构；函数一律运行期按路径现调。
class JsCategoryDeclaration {
  const JsCategoryDeclaration({
    this.title = '',
    this.enableRankingPage = false,
    this.parts = const <JsCategoryPart>[],
    this.optionGroups = const <JsCategoryOptionGroup>[],
    this.rankingOptions = const <JsCategoryOptionValue>[],
    this.hasRankingLoad = false,
    this.needsProbe = false,
  });

  /// 源明确没有分类目录（安装期探针/老索引静态解析的确定结论）。
  static const JsCategoryDeclaration none = JsCategoryDeclaration();

  /// 结构未知：需要运行期用引擎补探。
  ///
  /// 与 [none] 的区别是「不知道」与「没有」：把「不知道」当成 [none] 会让用户
  /// 现有源永远没有分类页签；把 [none] 当成「不知道」又会让没有分类的源凭空
  /// 多一个打开就报错的页签。
  static const JsCategoryDeclaration unknown = JsCategoryDeclaration(
    needsProbe: true,
  );

  /// `category.title`（venera 用作页标识；这里只作参考，不参与入口 ID）。
  final String title;

  /// `category.enableRankingPage`：是否展示 `categoryComics.ranking` 榜单页。
  final bool enableRankingPage;

  final List<JsCategoryPart> parts;

  /// `categoryComics.optionList`（分类结果页的筛选组）。
  final List<JsCategoryOptionGroup> optionGroups;

  /// `categoryComics.ranking.options`（榜单期数）。
  final List<JsCategoryOptionValue> rankingOptions;

  /// `categoryComics.ranking.load` 是否存在（函数本体不读，只记布尔）。
  final bool hasRankingLoad;

  /// 结构不完整（静态解析遇到表达式/动态 loader），首次打开需引擎补探。
  final bool needsProbe;

  /// 是否有可展示的分类分组。动态分组没有静态条目但仍是可用目录。
  bool get hasDirectory => parts.isNotEmpty;

  bool get hasDynamicParts => parts.any((part) => part.isDynamic);

  /// 是否应该出现「榜单」页签。
  ///
  /// 三个条件缺一不可：venera 用 `enableRankingPage` 开关榜单页；
  /// 没有 `load` 函数据也就无法加载；没有期数选项就无法让用户选榜期
  /// （页面会给一个没有选项的榜单入口，点开只能看到默认那一档）。
  bool get hasRanking =>
      enableRankingPage && hasRankingLoad && rankingOptions.isNotEmpty;

  /// 这个声明是否应产生至少一个探索页签。
  bool get producesEntries => needsProbe || hasDirectory || hasRanking;

  /// 注册形态签名：绑定层用它判断要不要换掉注册表里的 Provider。
  ///
  /// 只包含影响**入口集合**的字段（分组名/类型/动态标记/选项与榜期数量），
  /// 不含条目列表：条目变化只影响目录内容，不需要重建 Provider。
  String get signature {
    final buffer = StringBuffer()
      ..write(title)
      ..write('|')
      ..write(enableRankingPage ? 1 : 0)
      ..write('|')
      ..write(hasRankingLoad ? 1 : 0)
      ..write('|')
      ..write(needsProbe ? 1 : 0)
      ..write('|');
    for (final part in parts) {
      buffer
        ..write(part.name)
        ..write('/')
        ..write(part.type)
        ..write('/')
        ..write(part.itemType)
        ..write('/')
        ..write(part.isDynamic ? 1 : 0)
        ..write('/')
        ..write(part.incomplete ? 1 : 0)
        ..write('/')
        ..write(part.items.length)
        ..write(';');
    }
    buffer.write('|');
    for (final group in optionGroups) {
      buffer
        ..write(group.type)
        ..write(':')
        ..write(group.options.length)
        ..write(';');
    }
    buffer.write('|');
    for (final option in rankingOptions) {
      buffer
        ..write(option.value)
        ..write(',');
    }
    return buffer.toString();
  }

  /// 写回索引时用的形态：**动态分组的条目一律清空**。
  ///
  /// 动态分组（`loader` 依赖用户数据/站点状态）的条目会随环境变化，存进索引
  /// 就再也刷不掉了；保留分组元信息（名称/动态标记）让下次冷启动知道「这里
  /// 仍要运行期现算」，而不是把一次运行期的结果当成静态真相。
  JsCategoryDeclaration persistedForm() => JsCategoryDeclaration(
        title: title,
        enableRankingPage: enableRankingPage,
        parts: <JsCategoryPart>[
          for (final part in parts)
            part.isDynamic
                ? JsCategoryPart(
                    name: part.name,
                    type: part.type,
                    itemType: part.itemType,
                    randomNumber: part.randomNumber,
                    isDynamic: true,
                    incomplete: part.incomplete,
                  )
                : part,
        ],
        optionGroups: optionGroups,
        rankingOptions: rankingOptions,
        hasRankingLoad: hasRankingLoad,
        // 补探过一次后结构不再是「未知」：动态分组靠 [hasDynamicParts] 继续
        // 运行期现算，静态分组已经是确定值。
        needsProbe: false,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'title': title,
        'enableRankingPage': enableRankingPage,
        if (hasRankingLoad) 'hasRankingLoad': true,
        if (needsProbe) 'needsProbe': true,
        'parts': <Map<String, dynamic>>[
          for (final part in parts) part.toJson(),
        ],
        if (optionGroups.isNotEmpty)
          'options': <Map<String, dynamic>>[
            for (final group in optionGroups) group.toJson(),
          ],
        if (rankingOptions.isNotEmpty)
          'ranking': <Map<String, dynamic>>[
            for (final option in rankingOptions) option.toJson(),
          ],
      };

  /// 从索引 JSON 解析。**只有 raw 不是对象时才返回 null**（结构损坏按未知处理）。
  static JsCategoryDeclaration? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final title = raw['title'];
    final parts = <JsCategoryPart>[];
    final rawParts = raw['parts'];
    var needsProbe = raw['needsProbe'] == true;
    if (rawParts is List) {
      for (final item in rawParts) {
        final parsed = JsCategoryPart.tryParse(item);
        if (parsed != null) parts.add(parsed);
      }
    } else if (raw.containsKey('parts')) {
      // 字段写了却不是数组：结构坏了，按未知处理（下次冷启动补探）。
      needsProbe = true;
    }
    final optionGroups = <JsCategoryOptionGroup>[];
    final rawGroups = raw['options'];
    if (rawGroups is List) {
      for (final item in rawGroups) {
        final parsed = JsCategoryOptionGroup.tryParse(item);
        if (parsed != null) optionGroups.add(parsed);
      }
    }
    final rankingOptions = <JsCategoryOptionValue>[];
    final rawRanking = raw['ranking'];
    if (rawRanking is List) {
      for (final item in rawRanking) {
        final parsed = JsCategoryOptionValue.tryParse(item);
        if (parsed != null) {
          rankingOptions.add(parsed);
        }
      }
    }
    return JsCategoryDeclaration(
      title: title is String ? title.trim() : '',
      enableRankingPage: raw['enableRankingPage'] == true,
      parts: parts,
      optionGroups: optionGroups,
      rankingOptions: rankingOptions,
      hasRankingLoad: raw['hasRankingLoad'] == true,
      needsProbe: needsProbe,
    );
  }

  /// 解析安装期探针（静态结构）或运行期补探（含动态分组条目）的返回值。
  ///
  /// 返回 `null` 表示探针没读到 `category` 对象（源没有分类或读取失败）——
  /// 安装期由调用方结合能力位决定是否写成 [none]；运行期由调用方报不支持。
  static JsCategoryDeclaration? fromProbe(Object? raw) {
    if (raw is! Map) return null;
    final rawParts = raw['parts'];
    final parts = <JsCategoryPart>[];
    if (rawParts is List) {
      for (final item in rawParts) {
        if (item is! Map) continue;
        final name = item['name'];
        final type = item['type'];
        final itemType = item['itemType'];
        final randomNumber = _intOrNull(item['randomNumber']);
        final items = <JsCategoryItem>[];
        final rawItems = item['items'];
        if (rawItems is List) {
          for (final value in rawItems) {
            final parsed = JsCategoryItem.tryParse(value);
            if (parsed != null) items.add(parsed);
          }
        }
        parts.add(JsCategoryPart(
          name: name is String ? name.trim() : '',
          type: type is String && type.trim().isNotEmpty
              ? type.trim()
              : JsCategoryPart.typeFixed,
          itemType: itemType is String && itemType.trim().isNotEmpty
              ? itemType.trim()
              : JsCategoryPart.itemTypeCategory,
          randomNumber: randomNumber,
          items: items,
          isDynamic: item['dynamic'] == true,
          incomplete: item['incomplete'] == true,
        ));
      }
    }
    final optionGroups = <JsCategoryOptionGroup>[];
    final rawGroups = raw['options'];
    if (rawGroups is List) {
      for (final item in rawGroups) {
        final parsed = JsCategoryOptionGroup.fromRawJs(item);
        if (parsed != null) optionGroups.add(parsed);
      }
    }
    final rankingOptions = <JsCategoryOptionValue>[];
    final rawRanking = raw['ranking'];
    if (rawRanking is List) {
      for (final item in rawRanking) {
        final parsed = JsCategoryOptionValue.tryParse(item);
        if (parsed != null) {
          rankingOptions.add(parsed);
        }
      }
    }
    return JsCategoryDeclaration(
      title: raw['title'] is String ? (raw['title'] as String).trim() : '',
      enableRankingPage: raw['enableRankingPage'] == true,
      parts: parts,
      optionGroups: optionGroups,
      rankingOptions: rankingOptions,
      hasRankingLoad: raw['hasRankingLoad'] == true,
      // 安装期/静态探针里出现 `incomplete` 说明部分分组只能运行期补探
      // （安装期引擎一般能求值表达式；这是给「静态文本解析」路径的同一模型兜底）。
      needsProbe: parts.any((part) => part.incomplete),
    );
  }

  @override
  String toString() =>
      'JsCategoryDeclaration(parts: ${parts.length}, ranking: $hasRanking, '
      'probe: $needsProbe)';
}
