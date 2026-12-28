/// nhentai 网页响应的**页面分类**（纯函数，不触网、不依赖 Flutter）。
///
/// ## 为什么需要分类
///
/// 详情与图片都抓 HTML。站点在「作品不存在 / 年龄门 / Cloudflare 挑战 / 改版」
/// 这些情况下可能返回 **200**，正文却不是目标页；此时状态码分辨不了，只有抓体
/// 的网络层能判定。分类结果直接决定返回哪个中文 hint（见
/// `OnlineSourceErrorHints`），**非目标页绝不继续交给解析器**。
///
/// ## gallery 判据必须是 DOM 选择器
///
/// 不能写成 `html.contains('id="cover"')` 这类字面匹配：真实页面的属性顺序、
/// 引号、附加属性都可能变化，字面匹配会把正常页判成未知页；而且执行者自写的
/// `contains` 夹具天然满足同一子串，测试也测不出真实页。因此这里统一用
/// `package:html` 的 `parse(html).querySelector(...)`。
///
/// ## 判定顺序
///
/// **gallery 先判**：正常页可能夹带站点脚本/统计标记，先判正常页可以避免误伤；
/// 只有确认不是目标页之后，才按 ageGate → challenge → unknownPage 细分。
library;

import 'package:html/parser.dart';

/// 一次 NH HTML 响应的页面种类。
enum NhentaiHtmlPageKind {
  /// 目标页（详情页 / 阅读器页），可以进入解析。
  gallery,

  /// 年龄确认页（站点匿名访问 18+ 内容时的 200 页面，缺少 `age_verified` 凭据）。
  ageGate,

  /// Cloudflare 人机验证页。
  challenge,

  /// 不是以上任何已知页面（站点改版 / 登录跳转页 / 其他异常页面）。
  unknownPage,
}

/// 详情页（`/g/{id}/`，空 id 时是 `/random`）分类。
///
/// gallery 判据：DOM 里同时存在 `#cover` 与 `div.tag-container`（计划 §P0-4 指定
/// 的唯一判据）。其余顺序：ageGate → challenge → unknownPage。
NhentaiHtmlPageKind classifyNhentaiDetailHtml(String html) {
  final document = parse(html);
  if (document.querySelector('#cover') != null &&
      document.querySelector('div.tag-container') != null) {
    return NhentaiHtmlPageKind.gallery;
  }
  return _classifyNonGallery(document.body?.text ?? '', html);
}

/// 阅读器页（`/g/{id}/1/`）分类。
///
/// gallery 判据：DOM 里存在 `#image-container`，且至少一个 `script` 的文本里带
/// `media_id`（读图脚本的实际落点）。
NhentaiHtmlPageKind classifyNhentaiReaderHtml(String html) {
  final document = parse(html);
  if (document.querySelector('#image-container') != null) {
    for (final script in document.querySelectorAll('script')) {
      if (script.text.contains('media_id')) {
        return NhentaiHtmlPageKind.gallery;
      }
    }
  }
  return _classifyNonGallery(document.body?.text ?? '', html);
}

/// 非 gallery 页的细分。
///
/// 年龄门/挑战页的正文或脚本里带固定标记；两者都不命中时归
/// [NhentaiHtmlPageKind.unknownPage]（改版或其它未知页面）。
NhentaiHtmlPageKind _classifyNonGallery(String bodyText, String rawHtml) {
  final text = bodyText.toLowerCase();
  final raw = rawHtml.toLowerCase();
  bool has(String marker) => text.contains(marker) || raw.contains(marker);

  // 年龄门：SvelteKit 年龄确认页的可见文案与 cookie 名。
  if (has('age_verified') ||
      has('are you 18 or older') ||
      has('age-gate')) {
    return NhentaiHtmlPageKind.ageGate;
  }
  // Cloudflare 挑战页：页面标题/校验脚本/挑战平台标记。
  if (has('just a moment') ||
      has('cf-browser-verification') ||
      has('challenge-platform') ||
      has('__cf_chl')) {
    return NhentaiHtmlPageKind.challenge;
  }
  return NhentaiHtmlPageKind.unknownPage;
}
