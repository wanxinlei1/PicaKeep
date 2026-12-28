/// EH 列表页的**纯 Dart 解析**。
///
/// 从 `eh_main_network.dart` 抽出来：那个文件依赖 Flutter 与 `base.dart`
/// （`appdata`），解析留在里面会让纯层测试无法用 `dart test` 运行。
/// 本文件只依赖 `dart:`、`package:html`（纯 Dart）与 EH 的纯模型。
library;

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';
import 'package:picakeep/tools/extensions.dart';

/// 列表页解析结果。
class EhParsedGalleryList {
  const EhParsedGalleryList({
    required this.galleries,
    required this.next,
    required this.rawRowCount,
    required this.failedRowCount,
    this.containerFound = false,
    this.containerRowCount = 0,
    this.documentGalleryLinkCount = 0,
  });

  final List<EhGalleryBrief> galleries;

  /// 下一页游标（已按响应地址解析成绝对 URL）；null 表示没有下一页。
  final String? next;

  /// 识别到的**候选**列表行数（画廊形状的行；含解析失败的坏行；
  /// 提示行 / 广告行不计入，见 [isEhCandidateGalleryRow]）。
  final int rawRowCount;

  /// **候选**行中解析失败的行数。
  final int failedRowCount;

  /// 页面里**存在**列表容器（`table.itg` / `div.gl1t` / 榜单的 `table.ptt`）。
  ///
  /// 用于区分两种"0 条"：真正的"无结果页"（页面里根本没有列表容器）与
  /// "容器在、我们却一行都没解析出来"（结构变了）。后者必须报解析失败，
  /// 否则界面会显示"没有内容"，把**解析故障伪装成空结果**。
  ///
  /// **不含 `div#gdt`**：那是画廊**详情页**缩略图容器，出现在列表请求里往往
  /// 说明"拿到的不是列表页"，把它当作"容器存在"是历史误报的来源（见 file
  /// 头部注释）。注意 `#gdt` 在列表页也会作为结果标题容器出现，所以**只用**
  /// [classifyEhListPage] 的 `#gn` 判详情页，不能单凭 `#gdt`。
  final bool containerFound;

  /// 探测到的列表容器内，**候选**行总数（含解析失败的坏行）。
  ///
  /// [rawRowCount] 只统计**命中四排版选择器**的行；本字段统计"容器里到底有
  /// 没有可读的行"。二者一起构成"结构变了"的**因果**判据：只有在同一个容器
  /// 内部"有行可读、却一行都读不出"才是真改版；容器为空（真实无结果页）不是。
  ///
  /// **口径（收紧后）**：只看 `table.itg` / `div.gl1t`，排除表头行
  /// （[isEhListHeaderRow]），且必须是**候选行**（[isEhCandidateGalleryRow]：
  /// 有 `/g/\d+/<hex>` 链接或 `div.glink`）。提示行 / 广告行不计入——否则
  /// 登录态空结果页（表体内只有一行「No hits found」）会被误判成改版。
  /// `table.ptt` 是分页导航，其中的 `tr` 是页码而非画廊数据行，同样不计入。
  /// `table.ptt` 仍参与 [containerFound] 的宽口径探测。
  final int containerRowCount;

  /// 整篇文档中**画廊链接**（`a[href]` 的 path 匹配 `/g/\d+/<hex>/?`）的数量。
  ///
  /// 这是**文档级**判据的原料：站点可以换 class、换层级、换表格，但列表页
  /// 不可能不输出画廊链接；反过来，无结果页本来就没有任何画廊链接。
  /// 数量只与 0 比较，**不与画廊条数比较**：一行 compact 数据行的封面与标题
  /// 各是一条 `/g/` 链接，真实页面里本值约为画廊数的 2 倍，精确条数无意义。
  ///
  /// **与 [containerRowCount] 正交**：后者回答「我们认识的容器里有没有行」，
  /// 本字段回答「页面里有没有画廊链接」，不依赖任何容器选择器。
  final int documentGalleryLinkCount;

  /// 识别到数据行却**全部**解析失败 —— 必须报 parse，不能伪装成空列表。
  ///
  /// [rawRowCount] 只含候选行，提示行不会让它为真：登录态空结果页因此
  /// 不会走这条分支。
  bool get allRowsFailed => rawRowCount > 0 && galleries.isEmpty;

  /// 该页是"解析失败"而不是"真的没有内容"。
  ///
  /// 判据（收紧后）：**同一容器内的矛盾**。
  ///
  /// - [allRowsFailed]：命中了排版选择器、拿到行，但每行都取不到字段；
  /// - `containerRowCount > 0`：容器里明明有**画廊形状**的行，却没有任何一行
  ///   命中四排版选择器（站点换了表格类名/层级）。
  ///
  /// 两者都要求"容器里真的有数据行"。真正的无结果页（容器都不存在、容器为空、
  /// 只有表头行、只有 `table.ptt` 页码行、**表体内只有提示行/广告行**）因此
  /// 不再被误报成"页面结构已变化"。
  ///
  /// - `documentGalleryLinkCount > 0 && galleries.isEmpty`：**文档级**兜底——
  ///   整篇文档里有画廊链接，却一条都没解析出来。前两条都依赖 `table.itg` /
  ///   `div.gl1t` 探测；站点把容器类名整体换掉时前两条同时失效
  ///   （`rawRowCount = 0`、`containerRowCount = 0`、`containerFound = false`），
  ///   只有这一条还能报出真改版。
  ///
  /// **只在此处**放宽是不够的：真正"拿到别的页面"（详情页 / 论坛跳转页）应由
  /// 请求层的 [classifyEhListPage] 前置识别按**落点**拦掉，而不是指望解析器
  /// 从正文反推。两条防线各管各的：这里管"容器在、行读不出"，那里管"落点不对"。
  ///
  /// 第三条为什么安全：
  /// - 与 `galleries.isEmpty` 取与，解析成功时它恒为假，不会因页面链接多而误报；
  /// - 请求层已用 `#gn` 拦掉详情页（[classifyEhListPage] 的 P6）；即便详情页
  ///   被误送进来，`div#gdt` 里的缩略图链接是 `/s/<hash>/<gid>-<n>`，
  ///   path 不匹配画廊形态，本字段仍为 0；
  /// - 登录态空结果页没有任何画廊链接，本字段为 0，第三条不触发。
  bool get isParseFailure =>
      allRowsFailed ||
      (rawRowCount == 0 && containerRowCount > 0) ||
      (documentGalleryLinkCount > 0 && galleries.isEmpty);
}

/// EH 列表页解析（四种布局 + 榜单名次列）。
///
/// [responseUri] 用于把相对 `next` 解析成绝对地址（重定向后 origin 会变）；
/// [leaderboard] 为 true 时 compact 表格首列是**名次**，后续列整体后移一位
/// （这是普通 compact 解析在榜单页会吞异常、返回假空列表的根因）。
EhParsedGalleryList parseEhGalleryList(
  String html, {
  required String responseUri,
  bool leaderboard = false,
}) {
  final document = parse(html);
  final galleries = <EhGalleryBrief>[];
  var rawRows = 0;
  var failedRows = 0;

  // ── compact mode（gltc）─────────────────────────────────────────────────
  //
  // **按特征识别，不按列下标。** 早先的实现照抄"第 0 列是类型、第 2 列是时间"
  // 这类下标假设，一旦站点增删列（榜单页多个名次列、收藏夹页没有上传者列、
  // 站点改版）就会整行解析失败；`try/catch` 把失败吞掉后表现为"假空列表"，
  // 也就是用户看到的"EH 加载不出任何内容"。
  //
  // 现在改为在**每一行内部**按语义选择器取字段：类型找 `div.cs`、封面找
  // `img`、星级找 `div.ir` 的 style、标题找 `div.glink` / `a[href*="/g/"]`、
  // 标签找 `div[title]`、页数找含 "pages" 的 div、时间找能被 `DateTime.parse`
  // 识别的 div、上传者取"非标题、非封面"的链接文本。列序与列数因此都不再重要，
  // 榜单的名次列也就天然不需要 [leaderboard] 做偏移（该参数仍保留用于分页导航）。
  // 后代选择器（不是 `> tbody > tr`）：真实站点源码里**没有** `<tbody>`，
  // 现能命中只是因为 html5lib 的 "in table" 插入模式遇 `<tr>` 会
  // `startTagImplyTbody` 自动补出来。那是**解析器实现细节**，换解析库或
  // 升级到行为不同的版本就会静默归零。后代选择器语义等价且无此依赖。
  for (var item in document.querySelectorAll('table.itg.gltc tr')) {
    if (isEhListHeaderRow(item)) continue;
    // 提示行/广告行没有画廊形状：在计数之前跳过，避免空结果页被当成改版。
    if (!isEhCandidateGalleryRow(item)) continue;
    rawRows++;
    try {
      final brief = parseEhCompactRow(item, responseUri);
      if (brief == null) {
        failedRows++;
        continue;
      }
      galleries.add(brief);
    } catch (e) {
      // 空行 / 被屏蔽行 / 结构异常
      failedRows++;
    }
  }

  // ── Thumbnail mode（gl1t）──────────────────────────────────────────────
  for (var item in document.querySelectorAll('div.gl1t')) {
    // 卡片本身就是"行"：无画廊链接/无 glink 的占位卡片不计入。
    if (!isEhCandidateGalleryRow(item)) continue;
    rawRows++;
    try {
      final title = item.querySelector('a')?.text ?? 'Unknown';
      final type =
          item.querySelector('div.gl5t > div > div.cs')?.text ?? 'Unknown';
      final time = item
              .querySelectorAll('div.gl5t > div > div')
              .firstWhereOrNull(
                  (element) => DateTime.tryParse(element.text) != null)
              ?.text ??
          'Unknown';
      final coverPath = item.querySelector('img')?.attributes['src'] ?? '';
      final stars = _starsFromPosition(
          item.querySelector('div.gl5t > div > div.ir')?.attributes['style'] ??
              '');
      final link = item.querySelector('a')?.attributes['href'] ?? '';
      final pages = int.tryParse(item
              .querySelectorAll('div.gl5t > div > div')
              .firstWhereOrNull((element) => element.text.contains('pages'))
              ?.text
              .nums ??
          '');
      final brief = EhGalleryBrief(
          title, type, time, '', coverPath, stars ?? 0, link, [],
          pages: pages, starsKnown: stars != null);
      final normalized = normalizeEhGalleryBrief(brief, responseUri);
      if (normalized == null) {
        failedRows++;
        continue;
      }
      galleries.add(normalized);
    } catch (e) {
      failedRows++;
    }
  }

  // ── Extended mode（glte）───────────────────────────────────────────────
  for (var item in document.querySelectorAll('table.itg.glte tr')) {
    if (isEhListHeaderRow(item)) continue;
    if (!isEhCandidateGalleryRow(item)) continue;
    rawRows++;
    try {
      final title =
          item.querySelector('td.gl2e > div > a > div > div.glink')?.text ??
              'Unknown';
      final type =
          item.querySelector('td.gl2e > div > div.gl3e > div.cn')?.text ??
              'Unknown';
      final time = item
              .querySelectorAll('td.gl2e > div > div.gl3e > div')
              .firstWhereOrNull(
                  (element) => DateTime.tryParse(element.text) != null)
              ?.text ??
          'Unknown';
      final uploader =
          item.querySelector('td.gl2e > div > div.gl3e > div > a')?.text ??
              'Unknown';
      final coverPath =
          item.querySelector('td.gl1e > div > a > img')?.attributes['src'] ??
              '';
      final stars = _starsFromPosition(item
              .querySelector('td.gl2e > div > div.gl3e > div.ir')
              ?.attributes['style'] ??
          '');
      final link =
          item.querySelector('td.gl1e > div > a')?.attributes['href'] ?? '';
      final tags = item
          .querySelectorAll('div.gt, div.gtl')
          .map((e) => e.attributes['title'] ?? '')
          .where((e) => e.isNotEmpty)
          .toList();
      final pages = int.tryParse(item
              .querySelectorAll('td.gl2e > div > div.gl3e > div')
              .firstWhereOrNull((element) => element.text.contains('pages'))
              ?.text
              .nums ??
          '');
      final brief = EhGalleryBrief(
          title, type, time, uploader, coverPath, stars ?? 0, link, tags,
          pages: pages, starsKnown: stars != null);
      final normalized = normalizeEhGalleryBrief(brief, responseUri);
      if (normalized == null) {
        failedRows++;
        continue;
      }
      galleries.add(normalized);
    } catch (e) {
      failedRows++;
    }
  }

  // ── minimal mode（gltm）────────────────────────────────────────────────
  for (var item in document.querySelectorAll('table.itg.gltm tr')) {
    if (isEhListHeaderRow(item)) continue;
    if (!isEhCandidateGalleryRow(item)) continue;
    rawRows++;
    try {
      final title =
          item.querySelector('td.gl3m > a > div.glink')?.text ?? 'Unknown';
      final type = item.querySelector('td.gl1m > div.cs')?.text ?? 'Unknown';
      final time = item
              .querySelectorAll('td.gl2m > div')
              .firstWhereOrNull(
                  (element) => DateTime.tryParse(element.text) != null)
              ?.text ??
          'Unknown';
      final uploader =
          item.querySelector('td.gl5m > div > a')?.text ?? 'Unknown';
      var coverPath =
          item.querySelector('td.gl2m > div > div > img')?.attributes['src'];
      final link = item.querySelector('td.gl3m > a')?.attributes['href'] ?? '';
      final stars = _starsFromPosition(
          item.querySelector('td.gl4m > div.ir')?.attributes['style'] ?? '');
      final brief = EhGalleryBrief(
          title, type, time, uploader, coverPath ?? '', stars ?? 0, link, [],
          starsKnown: stars != null);
      final normalized = normalizeEhGalleryBrief(brief, responseUri);
      if (normalized == null) {
        failedRows++;
        continue;
      }
      galleries.add(normalized);
    } catch (e) {
      failedRows++;
    }
  }

  // ── 下一页游标 ─────────────────────────────────────────────────────────
  String? next;
  if (leaderboard) {
    next = _parseToplistNext(document, responseUri);
  } else {
    next = resolveEhListCursor(
        document.getElementById('dnext')?.attributes['href'], responseUri);
  }

  // 页面里是否存在列表容器：用于把"结构变了导致一行都没解析出"与真正的
  // "无结果页"区分开（后者不该被报成解析失败）。
  //
  // **`div#gdt` 已移出探测**：它是画廊**详情页**容器。搜索词恰好只命中一本时
  // 站点会 302 到详情页，此时页面里没有 `table.itg`，但有一个 `div#gdt`；
  // 旧判据把它算成"列表容器存在"+"零数据行" → 误报"页面结构已变化"。
  // 它是**误判来源**，不是结构变化的证据。
  //
  // 探测刻意**宽**（`table.itg` 不过滤类名）：这里问的是"页面像不像列表页"，
  // 宁可多认几个容器，也不能因为类名变了就漏掉真实改版。
  final containers =
      document.querySelectorAll('table.itg, div.gl1t, table.ptt');
  final containerFound = containers.isNotEmpty;
  // 容器内 `tr` 候选行数：与 rawRows 一起构成"同容器内矛盾"的因果判据。
  //
  // 只统计**真正承载画廊行**的容器（`table.itg` / `div.gl1t`），且排除表头行：
  // - `table.ptt` 是分页导航，它的 `tr` 是页码不是画廊；算进来会让
  //   「No hits found + 页码表」的空结果页被判成结构变化（P02）；
  // - 表头行（`<th>` / `.glhide`）没有画廊数据；算进来会让「只有表头的
  //   收藏夹空文件夹 / 空搜索结果页」被判成结构变化（P01）。
  // `containerFound` 不受影响：它仍是宽口径（含 `table.ptt`），回答的是
  // "页面像不像列表页"。
  final rowContainers = document.querySelectorAll('table.itg, div.gl1t');
  final containerRowCount = rowContainers
      .expand((container) => container.querySelectorAll('tr'))
      .where((row) => !isEhListHeaderRow(row))
      .where(isEhCandidateGalleryRow)
      .length;

  // 文档级兜底判据的原料：整篇文档中形如 `/g/<gid>/<hex>` 的链接数。
  //
  // 只查 `a[href]` 再比较 `uri.path`，不直接对整段 HTML 跑正则：正文里
  // 脚本/注释中的字符串不是真正的列表链接，按 DOM 链接取才是「页面里可点的
  // 画廊入口」这一语义。只比较 path、**不要求 host**：站点给的是相对地址
  // `/g/1/aaaa/`，host 合法性由 [normalizeEhGalleryBrief] 负责，两层职责不重叠。
  final documentGalleryLinkCount = document
      .querySelectorAll('a[href]')
      .where((anchor) {
        final uri = Uri.tryParse(anchor.attributes['href'] ?? '');
        return uri != null && _ehGalleryPathPattern.hasMatch(uri.path);
      })
      .length;

  return EhParsedGalleryList(
    galleries: galleries,
    next: next,
    rawRowCount: rawRows,
    failedRowCount: failedRows,
    containerFound: containerFound,
    containerRowCount: containerRowCount,
    documentGalleryLinkCount: documentGalleryLinkCount,
  );
}

/// 列表请求实际落在什么页面上。
///
/// 请求层在解析前用它做**前置识别**：命中非列表页时直接报"登录态/网络"，
/// 不再把详情页/跳转页塞给解析器，从源头消除"页面结构已变化"的误报。
enum EhListPageKind {
  /// 像是正常的列表页（或至少不是下面几种可明确识别的异常页）。
  normal,

  /// 拿到的是登录/跳转页（cookie 失效、里站未登录）。
  loginRequired,

  /// 拿到的是论坛/API 端点或自环落地页 —— 仍是登录态问题的表现。
  unexpectedEndpoint,

  /// 拿到的不是登录问题，而是**传输/访问层**异常：封禁页、CF 拦截页、
  /// 纯空白正文、连 HTML 壳都不完整的截断响应。
  ///
  /// 与 [loginRequired] 分开是本次修复的**核心语义**：短 ≠ 没登录。
  /// 请求层把它映射成 `ResErrorCode.network`，文案不含「登录」。
  network,
}

/// 判定列表请求的落点，**纯函数**（不触网、不依赖 Flutter）。
///
/// **判定顺序 = 证据强度顺序，先命中先返回**：
/// 落点（URI）→ 正文结构 → 状态码 → 正文文案。正文**长度只做日志**，
/// 不参与「未登录」判定——「短」不等于「没登录」。
///
/// [minShellLength] 是「HTML 壳下限」：只在**完全没有结构标记、没有空结果文案、
/// 没有登录表单签名**时，用来拦住「连 HTML 壳都不完整」的传输截断。
/// 默认 512：真实零结果页 5398 字符（`025-evidence/public-capture.json` 的
/// `Characters`；样本纯 ASCII，故字符数与字节数相同），远高于该下限。
///
/// **`statusCode` 判据在生产大多不可达**：[requestWithUri] 的 `dio.get` 未设
/// `validateStatus`，dio 5.4.1 默认只接受 200–299，4xx 会抛 `DioException`
/// 落到请求层的 catch 分支，走不到这里。此处的状态码分支是**纯函数契约**
/// 与 `followRedirects: false` 实现的兜底，不是生产 403 的拦截点。
///
/// 注意：`?poni=no` 自环在 dio 侧就会被判成 Redirect loop 落到 network 分支，
/// 这里对它的识别是**兜底**。两条路径都归到"登录态/非列表页"，不冲突。
EhListPageKind classifyEhListPage({
  required String finalUri,
  required String body,
  int? statusCode,
  int minShellLength = 512,
}) {
  final uri = Uri.tryParse(finalUri);
  if (uri == null) return EhListPageKind.unexpectedEndpoint;

  // ── P2：落点级登录证据（最强）─────────────────────────────────────────
  // 站点的登录跳转页；即使正文很短也保有最高优先级。
  if (uri.path.contains('bounce_login.php')) {
    return EhListPageKind.loginRequired;
  }

  // ── P3/P4/P5：落错端点 ────────────────────────────────────────────────
  final host = uri.host.toLowerCase();
  // 论坛跳转：里站无 cookie 时 302 到 forums；`remoteapi.php` 是同一链路的
  // API 落点。两者都不是列表页。
  if (host == 'forums.e-hentai.org' || host.endsWith('.forums.e-hentai.org')) {
    return EhListPageKind.unexpectedEndpoint;
  }
  if (uri.path.contains('remoteapi.php')) {
    return EhListPageKind.unexpectedEndpoint;
  }
  // 只认 `?poni=no` 自环；注释原先写的是 `?poni=no`，旧实现却匹配任意
  // `poni` 键，口径宽于证据，收窄到精确值。
  if (uri.queryParameters['poni'] == 'no') {
    return EhListPageKind.unexpectedEndpoint;
  }

  // ── P6：详情页标题容器（`#gn` 专属）→ 落错页 ──────────────────────────
  // 先于结构判据：详情页里若偶发表格，结构判据会把它放过。
  //
  // **刻意不单独用 `id="gdt"` 判定**：`#gdt` 也出现在严格列表页里
  // （`<div id="gdt">Search results for "..."</div>`，见
  // `test/eh_list_page_guard_test.dart` 的真实形态夹具与站点实测），
  // 只按 `#gdt` 判会把正常列表页当成详情页。`#gn` 才是详情页专属标题。
  if (body.contains('id="gn"')) {
    return EhListPageKind.unexpectedEndpoint;
  }

  // ── P7：结构命中 → 列表页 ─────────────────────────────────────────────
  // 是否改版交给解析器（`isParseFailure`）。结构优先于长度。
  final hasListStructure = body.contains('table.itg') ||
      body.contains('div.gl1t') ||
      body.contains('table.ptt');

  // ── P8：真空结果 ──────────────────────────────────────────────────────
  // 公开样本 `025-evidence/public-empty.html` 既无列表容器，也含该文案。
  final hasNoHits = body.contains('No hits found');

  if (hasListStructure) return EhListPageKind.normal;
  if (hasNoHits) return EhListPageKind.normal;

  // ── P9/P10：状态码（排在长度之前，短 4xx 不会落进登录分支）────────────
  if (statusCode != null) {
    if (statusCode == 401) return EhListPageKind.loginRequired;
    if (statusCode == 403) return EhListPageKind.unexpectedEndpoint;
    if (statusCode >= 500) return EhListPageKind.network;
    if (statusCode >= 300 && statusCode < 400) {
      // 跳转链未完成：拿到的不是最终列表页。
      return EhListPageKind.unexpectedEndpoint;
    }
    if (statusCode >= 400 && statusCode < 500) {
      return EhListPageKind.unexpectedEndpoint;
    }
  }

  // ── P11：正文级登录证据（唯一允许"由正文判登录"的方式）───────────────
  if (body.contains('ipb_member_id') || body.contains('ipb_pass_hash')) {
    return EhListPageKind.loginRequired;
  }

  // ── P12：封禁 / 拦截 → 网络或访问问题，**不是**登录失效 ───────────────
  // 只匹配正文：`cf-mitigated` 是响应头，分类器拿不到。
  const blockedMarkers = [
    'Access restricted',
    'temporarily banned',
    'Just a moment',
    'cf-browser-verification',
  ];
  for (final marker in blockedMarkers) {
    if (body.contains(marker)) return EhListPageKind.network;
  }

  // ── P13：纯空白正文 → 传输异常，不是登录证据 ──────────────────────────
  // 生产路径上 `data.isEmpty` 已先抛异常，此处只覆盖纯函数契约。
  if (body.trim().isEmpty) return EhListPageKind.network;

  // ── P14：连 HTML 壳都不完整 → 传输截断 ────────────────────────────────
  // 长度只作**壳下限**的辅助条件，且必须同时没有任何结构/文案证据
  // （上面已按 P7/P8/P11 早退）。
  if (body.length < minShellLength) return EhListPageKind.network;

  // ── P15：交给解析器 ───────────────────────────────────────────────────
  // 长正文但无结构：无容器 → 真空结果；有容器 → 由 isParseFailure 判改版。
  return EhListPageKind.normal;
}

/// 该 `tr` 是否是**表头行**（不是一条画廊，不该计入 [EhParsedGalleryList.failedRowCount]）。
///
/// 真实 compact 表头行的原样形态（实测）：
/// `<tr><th></th><th>Published</th><th>Title</th><th class="glhide">Uploader</th></tr>`
/// ——它**同时**带 `<th>` 与 `class="glhide"`。旧实现靠"行内没有 `/g/` 链接"让它
/// 隐式失败，使 `failedRowCount` **恒定 +1**——那个 +1 会污染诊断日志，也会让
/// "仅 1 行且解析失败"这类边界统计偏移。
///
/// **`.glhide` 不是表头专属特征**：真实 compact **数据行**的第 4 格就是
/// `<td class="gl4c glhide">`（站点用它隐藏"上传者"列），而 `querySelector` 查的是
/// **整行后代**，于是"行内有 `.glhide`"会把**每一行数据**都判成表头——它们随即在
/// `rawRows++` **之前**被跳过，日志因此同时出现 `rows=0` 与 `failed=0`。
///
/// 判据顺序即**证据强度**顺序，不要调换：
/// 1. 行内存在 `<th>`（表头语义，站点改版时依然如此）→ 表头；
/// 2. 行内有画廊链接 `a[href*="/g/"]` → **数据行的强证据**，否决第 3 步的兜底；
/// 3. 行内有 `.glhide` → 表头（启发式兜底）。
///
/// 为什么保留 `.glhide` 兜底：extended（`glte`）与 minimal（`gltm`）排版当前站点
/// 并未发出，其表头真实形态**未实测**；万一它们的表头行没有 `<th>`，兜底仍能拦住。
/// 而表头行不含 `/g/` 链接，第 2 步的否决不会误伤它——**两条判断互不冲突**。
bool isEhListHeaderRow(dom.Element row) {
  if (row.querySelector('th') != null) return true;
  // 行内有画廊链接即为数据行的强证据，否决下面的启发式兜底：
  // 真实数据行第 4 格是 td.gl4c.glhide（站点用它隐藏上传者列），
  // querySelector('.glhide') 查的是整行后代，会把每一行数据都误判成表头。
  if (row.querySelector('a[href*="/g/"]') != null) return false;
  return row.querySelector('.glhide') != null;
}

/// 该节点是否**像一条画廊数据行**（候选行）。
///
/// 判据只看**结构形状**，不看文案：站点把「No hits found」本地化、改成
/// 提示块、或者往表体里塞广告/占位行时，这些行都不会有 `/g/<gid>/<token>`
/// 链接，因此不会被当成数据行。
///
/// 与 [isEhListHeaderRow] 的关系：表头判据回答「这行是不是数据」，本判据
/// 回答「这节点像不像画廊」。二者都通过的节点才计入
/// [EhParsedGalleryList.rawRowCount] / `failedRowCount` / `containerRowCount`。
///
/// 链接按 `uri.path` 比较、**不要求 host**：站点给的是相对地址（`/g/1/aaaa/`），
/// host 合法性由 [normalizeEhGalleryBrief] 负责，两层职责不重叠。
/// `div.glink` 是第二入口：站点把 `href` 改成 JS 伪链接时，只要标题格还在，
/// 这行仍是候选行——这是「真改版仍要能报出来」的保险。
bool isEhCandidateGalleryRow(dom.Element node) {
  if (node.querySelector('div.glink') != null) return true;
  for (final anchor in node.querySelectorAll('a[href]')) {
    final href = anchor.attributes['href'] ?? '';
    final uri = Uri.tryParse(href);
    if (uri == null) continue;
    if (_ehGalleryPathPattern.hasMatch(uri.path)) return true;
  }
  return false;
}

/// 解析 compact 表格的一行（按特征，不按列下标）。
///
/// 返回 `null` 表示该行不是一条可用的画廊（空行、被屏蔽行、缺关键字段）。
/// 公开是为了让纯层测试能直接对单行夹具回归（本文件不依赖 Flutter）。
EhGalleryBrief? parseEhCompactRow(dom.Element row, String responseUri) {
  // 封面：行内第一个 img；懒加载时 src 可能是占位 data:，回退 data-src。
  final img = row.querySelector('img');
  var cover = img?.attributes['src'] ?? '';
  if (cover.isEmpty || cover.startsWith('data:')) {
    final lazy = img?.attributes['data-src'];
    if (lazy != null && lazy.isNotEmpty) cover = lazy;
  }

  // 标题 + 链接：优先 glink（compact/extended 共用），退到行内首个画廊链接。
  final galleryAnchors = row
      .querySelectorAll('a')
      .where((a) => (a.attributes['href'] ?? '').contains('/g/'))
      .toList();
  final titleAnchor = galleryAnchors.isEmpty ? null : galleryAnchors.first;
  final title =
      (row.querySelector('div.glink')?.text ?? titleAnchor?.text ?? '').trim();
  final link = titleAnchor?.attributes['href'] ?? '';

  // 类型：compact 用 div.cs。
  final type = row.querySelector('div.cs')?.text.trim() ?? '';

  // 星级：div.ir 的 background-position。
  final stars = _starsFromPosition(
      row.querySelector('div.ir')?.attributes['style'] ?? '');

  // 标签：带 title 属性的标签格（namespace:tag）。
  final tags = row
      .querySelectorAll('div[title]')
      .map((e) => e.attributes['title'] ?? '')
      .where((e) => e.isNotEmpty)
      .toList();

  // 时间：能被 DateTime.parse 识别的 div（EH 的格式是 yyyy-MM-dd HH:mm）。
  var time = '';
  for (final div in row.querySelectorAll('div')) {
    final text = div.text.trim();
    if (text.isEmpty || text.length > 24) continue;
    if (DateTime.tryParse(text) != null) {
      time = text;
      break;
    }
  }

  // 页数：含 "pages" 的 div。
  int? pages;
  for (final div in row.querySelectorAll('div')) {
    final text = div.text;
    if (!text.contains('pages')) continue;
    final parsed = int.tryParse(text.nums);
    if (parsed != null && parsed > 0) {
      pages = parsed;
      break;
    }
  }

  // 上传者：行内的**其他**链接文本（非标题、非封面）。
  //
  // 判据是"这个链接**不是**标题链接"而不是"它不等于第一个画廊链接"：真实
  // 站点里封面缩略图**也是** `/g/...` 链接，于是 `galleryAnchors.first` 是封面
  // 而不是标题，标题链接会被当成"另一个链接"从而**拿标题冒充上传者**。
  // 同时排除含 `div.glink` 的链接（标题格的显式特征）、含 `img` 的（封面）
  // 与标题链接自身。
  var uploader = '';
  for (final anchor in row.querySelectorAll('a')) {
    if (identical(anchor, titleAnchor)) continue;
    if (anchor.querySelector('img') != null) continue;
    if (anchor.querySelector('div.glink') != null) continue;
    final text = anchor.text.trim();
    if (text.isEmpty) continue;
    uploader = text;
    break;
  }

  final brief = EhGalleryBrief(
      title, type, time, uploader, cover, stars ?? 0, link, tags,
      pages: pages, starsKnown: stars != null);
  return normalizeEhGalleryBrief(brief, responseUri);
}

/// 榜单分页：`table.ptt` 里的 `>` / `Next` 链接。
///
/// 不查普通 `#dnext` —— toplist 的翻页导航是另一套 DOM。
String? _parseToplistNext(dom.Document document, String responseUri) {
  for (final anchor in document.querySelectorAll('table.ptt a')) {
    final text = anchor.text.trim();
    if (text == '>' || text == 'Next' || text == '下一頁') {
      return resolveEhListCursor(anchor.attributes['href'], responseUri);
    }
  }
  return null;
}

/// 把列表游标候选值解析成绝对地址。
///
/// 丢弃空值与自环（解析结果等于当前页地址）；相对地址按 [responseUri] 解析；
/// 非允许站点的地址直接丢弃。
String? resolveEhListCursor(String? raw, String responseUri) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty) return null;
  final resolved =
      Uri.tryParse(responseUri)?.resolve(value).toString() ?? value;
  if (resolved == responseUri) return null;
  final host = Uri.tryParse(resolved)?.host.toLowerCase() ?? '';
  if (!isAllowedEhHost(host)) return null;
  return resolved;
}

/// 允许的 EH 站点 host（表站 / 里站）。
bool isAllowedEhHost(String host) {
  if (host.isEmpty) return false;
  return host == 'e-hentai.org' ||
      host == 'www.e-hentai.org' ||
      host == 'exhentai.org' ||
      host == 'www.exhentai.org' ||
      host.endsWith('.e-hentai.org') ||
      host.endsWith('.exhentai.org');
}

/// 探索列表条目的最小合法性校验。
///
/// 必须有**可识别的画廊链接**（`/g/<gid>/<token>`）与非空标题，排除空串和字面量
/// `"null"`；否则坏响应会被伪装成"空列表成功"。
///
/// 相对链接（`/g/1/abc/`）先按 [responseUri] 补成绝对地址再判断：站点偶尔返回
/// 相对 href，而条目 id 的公共契约是"完整画廊 URL"，直接放行会让详情/图片请求
/// 拿到不可用地址。
EhGalleryBrief? normalizeEhGalleryBrief(
  EhGalleryBrief brief,
  String responseUri,
) {
  final title = brief.title.trim();
  if (title.isEmpty || title == 'null') return null;
  final raw = brief.link.trim();
  if (raw.isEmpty || raw == 'null') return null;

  final uri = Uri.tryParse(raw);
  if (uri == null) return null;
  final resolved =
      uri.hasScheme ? uri : Uri.tryParse(responseUri)?.resolve(raw) ?? uri;
  final host = resolved.host.toLowerCase();
  if (!isAllowedEhHost(host)) return null;
  if (!_ehGalleryPathPattern.hasMatch(resolved.path)) return null;

  if (!uri.hasScheme) {
    brief.link = resolved.toString();
  }
  brief.title = title;
  return brief;
}

/// 兼容包装：只判断不做补全（供纯校验使用）。
bool isValidEhGalleryBrief(EhGalleryBrief brief) =>
    _hasEhGalleryShape(brief.link) && _hasEhTitle(brief.title);

bool _hasEhTitle(String title) {
  final value = title.trim();
  return value.isNotEmpty && value != 'null';
}

bool _hasEhGalleryShape(String link) {
  final value = link.trim();
  if (value.isEmpty || value == 'null') return false;
  final uri = Uri.tryParse(value);
  if (uri == null || !isAllowedEhHost(uri.host.toLowerCase())) return false;
  return _ehGalleryPathPattern.hasMatch(uri.path);
}

/// 画廊 URL 的 path 形态：`/g/<数字 gid>/<十六进制 token>[/]`。
///
/// 全文件共四处在用（候选行判据、列表解析的文档级计数、brief 归一化校验、
/// 兼容包装的形状校验），抽成常量只为保证口径**永远一致**——判据之间对
/// 「什么算画廊链接」有分歧时，正例会静默变成反例。
final RegExp _ehGalleryPathPattern = RegExp(r'^/g/\d+/[0-9a-fA-F]+/?$');

double? _starsFromPosition(String position) {
  final match = RegExp(r'background-position:\s*(-?\d+)px\s+(-?\d+)px')
      .firstMatch(position);
  if (match == null) return null;
  final x = int.parse(match[1]!);
  final y = int.parse(match[2]!);
  if (!{0, -16, -32, -48, -64}.contains(x) || !{-1, -21}.contains(y)) { return null; }
  return 5 + x / 16 - (y == -21 ? .5 : 0);
}
