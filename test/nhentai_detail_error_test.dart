/// NH 详情/读图页的**页面分类 + 安全解析 + 错误 hint + 诊断日志**测试（计划 64 §P0-4）。
///
/// 全部走 `NhentaiNetwork.forTesting(get:)` 夹具，不触网。覆盖：
/// - gallery 判据必须走 DOM：属性顺序互换 / 单引号 / 附加属性都必须判正常页；
/// - 年龄门 / Cloudflare 挑战 / 未知页 → `parse` 码 + 对应中文 hint，future 正常完成不抛；
/// - 详情缺单个关键选择器 / 空 id 缺 `h3#gallery_id` → structureChanged，不抛；
/// - 推荐区结构异常 → 只跳过该推荐项，整页仍成功；
/// - `getImages` 同样的 4 类页面 + 正常读图页；
/// - 每次失败日志含 `kind=` 与 `head=`（真机 T3 依赖这两个字段定位）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error_hints.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/nhentai_network/nhentai_page_classifier.dart';
import 'package:picakeep/network/res.dart';

/// **近似夹具（非真实抓取）**：选择器/嵌套按真实详情页形态拼成。
///
/// 不是应用自造的 `contains` 字符串：属性带真实页面常见的 `data-v-*`、
/// 封面在 `div#cover > a > img`、标题是 `h1.title > span`、标签按
/// `div.tag-container` 分组、推荐区是 `div.gallery`。
/// **真实基准待 T3**：匿名请求 `https://nhentai.net/g/1/` 只返回年龄门页
/// （2026-12-05 实测 HTTP 200），完整 gallery 页需登录/年龄凭据，未抓取。
const String _realDetailHtml = '''
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Sample Gallery - nhentai</title>
  <script>window.__sveltekit_data = {"type":"data"}</script>
</head>
<body class="detail" data-v-1a2b3c4d>
  <div id="content" data-v-1a2b3c4d>
    <div id="cover" class="cover" data-v-1a2b3c4d>
      <a href="/g/123456/1/"><img src="https://t.nhentai.net/galleries/123456/cover.jpg" alt="cover" /></a>
    </div>
    <h1 class="title" data-v-1a2b3c4d>
      <span class="before">[Circle] </span><span class="pretty">Sample Gallery Title</span>
      <span class="after"> (English)</span>
    </h1>
    <h2 class="title"><span class="before">[Circle] </span><span class="pretty">Sample Gallery</span></h2>
    <div class="tag-container">Tags: <span class="tags"><span class="name">big breasts</span><span class="name">full color</span></span></div>
    <div class="tag-container">Artists: <span class="tags"><span class="name">someone</span></span></div>
    <div class="tag-container">Uploaded: <time datetime="2020-01-02T03:04:05Z">2020-01-02</time></div>
    <div id="thumbnail-container">
      <div class="gallery" data-tags="12227 20905">
        <a href="/g/654321/"><img src="https://t.nhentai.net/galleries/654321/cover.jpg" /></a>
        <div class="caption">Recommended 1</div>
      </div>
    </div>
    <button id="favorite"><span class="text">Favorite</span></button>
  </div>
</body>
</html>
''';

/// 正常 gallery 夹具；可单独关掉一个关键选择器，构造「缺单字段」用例。
///
/// 注意：`#cover` / `div.tag-container` 缺任何一个都会被分类器判成非 gallery
/// （这是计划指定的判据），所以「进入解析后再缺字段」的用例必须保留这两个
/// 选择器、只破坏内部字段（如封面 img 无 src、缺 h1.title）。
String _detailHtml({
  bool coverElement = true,
  bool coverSrc = true,
  bool title = true,
  bool tagContainer = true,
  bool brokenTagGroup = false,
  bool galleryId = false,
  String extraGallery = '',
}) =>
    '''
<html><body>
${coverElement ? '<div id="cover"><a href="/g/123456/1/"><img${coverSrc ? ' src="https://t.nhentai.net/galleries/123456/cover.jpg"' : ''} /></a></div>' : ''}
${title ? '<h1 class="title"><span class="pretty">Sample Showcase</span></h1>' : ''}
<h2 class="title"><span>English</span></h2>
<div class="gallery" data-tags="12227 20905"><a href="/g/222/"><img src="https://t.nhentai.net/galleries/222/cover.jpg" /></a><div class="caption">Rec Good</div></div>
$extraGallery
${tagContainer ? '<div class="tag-container">Tags: <span class="name">big breasts</span></div>' : ''}
${brokenTagGroup ? '<div class="tag-container">   <span class="name">orphan</span></div>' : ''}
${galleryId ? '<h3 id="gallery_id">Gallery 777888</h3>' : ''}
</body></html>
''';

/// 2026-12-05 匿名实测 `https://nhentai.net/g/1/`（HTTP 200）的真实年龄门片段：
/// 页面是 SvelteKit 的出生日期表单（`age-gate` / `Are you 18 or older?`），
/// 无 `#cover` / `div.tag-container`；仅保留表单结构，不含任何成人内容。
/// 完整 gallery 页需登录/年龄凭据，未抓取（真实基准待 T3）。
const String _ageGateHtml = '''
<!doctype html>
<html lang="en">
<head><title>nhentai</title></head>
<body data-sveltekit-preload-data="off">
  <div style="display: contents"><div class="theme-black" id="app">
    <div class="age-gate svelte-1jlqtly">
      <form class="age-card svelte-1jlqtly">
        <h1 class="svelte-1jlqtly">Are you 18 or older?</h1>
        <p class="svelte-1jlqtly">This site is for adults only. Enter your date of birth to continue.</p>
        <div class="age-fields svelte-1jlqtly">
          <div class="age-field-wrap svelte-1jlqtly">
            <label for="age-month" class="svelte-1jlqtly">Month</label>
            <input id="age-month" class="age-field svelte-1jlqtly" type="text" inputmode="numeric" placeholder="MM" maxlength="2" required />
          </div>
          <div class="age-field-wrap svelte-1jlqtly">
            <label for="age-day" class="svelte-1jlqtly">Day</label>
            <input id="age-day" class="age-field svelte-1jlqtly" type="text" inputmode="numeric" placeholder="DD" maxlength="2" required />
          </div>
          <div class="age-field-wrap svelte-1jlqtly">
            <label for="age-year" class="svelte-1jlqtly">Year</label>
            <input id="age-year" class="age-field svelte-1jlqtly age-year" type="text" inputmode="numeric" placeholder="YYYY" maxlength="4" required />
          </div>
        </div>
        <div class="age-actions svelte-1jlqtly">
          <button type="button" class="age-btn svelte-1jlqtly">No</button>
          <button type="submit" class="age-btn primary svelte-1jlqtly">Yes, I'm 18 or older</button>
        </div>
      </form>
    </div>
  </div></div>
</body>
</html>
''';

const String _challengeHtml = '''
<html><body>
<title>Just a moment...</title>
<div id="challenge-stage">Checking your browser before accessing nhentai.net.</div>
<script src="/cdn-cgi/challenge-platform/h/b/orchestrate/chl_page/v1"></script>
</body></html>
''';

const String _unknownHtml = '''
<html><body><div id="app">Something unexpected happened.</div></body></html>
''';

const String _readerHtml = '''
<html><body>
<div id="image-container"><a href="/g/123456/2/"><img src="https://i.nhentai.net/galleries/123456/1.jpg" /></a></div>
<script>{"media_id": 123456, "body": "{\\"pages\\":[{\\"path\\":\\"galleries/123456/1.jpg\\"},{\\"path\\":\\"galleries/123456/2.jpg\\"}]}"}</script>
</body></html>
''';

NhentaiNetwork _networkFor(String html, {int status = 200}) =>
    NhentaiNetwork.forTesting(
      get: (url) async => Res(html, statusCode: status),
    );

/// 只从日志里找分类/解析日志（标题固定 `NH Detail` / `NH Reader`）。
List<Log> _logsOf(String title) =>
    LogManager.logs.where((log) => log.title == title).toList();

String _requireLogWith(String title, String marker) {
  final matching = _logsOf(title)
      .where((log) => log.content.contains(marker))
      .toList();
  expect(matching, isNotEmpty,
      reason: '应记录 $title 日志且包含 $marker，实际：'
          '${_logsOf(title).map((log) => log.content).join('\n')}');
  return matching.last.content;
}

void main() {
  setUp(() {
    LogManager.clear();
  });

  group('详情页分类器（DOM 判据，不是字面 contains）', () {
    test('真实片段与结构变体都判 gallery', () {
      expect(
        classifyNhentaiDetailHtml(_realDetailHtml),
        NhentaiHtmlPageKind.gallery,
      );
      // 属性顺序互换
      expect(
        classifyNhentaiDetailHtml(
          '<div class="cover" id="cover">x</div>'
          '<div class="tag-container">Tags: <span class="name">t</span></div>',
        ),
        NhentaiHtmlPageKind.gallery,
      );
      // 单引号
      expect(
        classifyNhentaiDetailHtml(
          "<div id='cover' class='cover'>x</div>"
          "<div class='tag-container'>Tags: <span class='name'>t</span></div>",
        ),
        NhentaiHtmlPageKind.gallery,
      );
      // 附加属性
      expect(
        classifyNhentaiDetailHtml(
          '<div id="cover" class="cover" data-v-abc data-x="1">x</div>'
          '<div class="tag-container" data-v-abc>Tags:</div>',
        ),
        NhentaiHtmlPageKind.gallery,
      );
    });

    test('只有 #cover 没有 tag-container 不是 gallery（判据必须两个都在）', () {
      expect(
        classifyNhentaiDetailHtml(
            '<html><body><div id="cover">x</div></body></html>'),
        NhentaiHtmlPageKind.unknownPage,
      );
    });

    test('年龄门 / 挑战 / 未知页按顺序识别', () {
      expect(
        classifyNhentaiDetailHtml(_ageGateHtml),
        NhentaiHtmlPageKind.ageGate,
      );
      expect(
        classifyNhentaiDetailHtml(_challengeHtml),
        NhentaiHtmlPageKind.challenge,
      );
      expect(
        classifyNhentaiDetailHtml(_unknownHtml),
        NhentaiHtmlPageKind.unknownPage,
      );
    });

    test('读图页分类：缺 #image-container 或缺 media_id script 都不算 gallery', () {
      expect(
        classifyNhentaiReaderHtml(_readerHtml),
        NhentaiHtmlPageKind.gallery,
      );
      expect(
        classifyNhentaiReaderHtml(
            '<div id="image-container"><a><img src="x"></a></div>'),
        NhentaiHtmlPageKind.unknownPage,
      );
    });
  });

  group('getComicInfo 正常 gallery（防分类器误伤）', () {
    test('真实片段可解析出标题/封面/标签/推荐', () async {
      final network = _networkFor(_realDetailHtml);
      final res = await network.getComicInfo('123456');
      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      final comic = res.data;
      expect(comic.id, '123456');
      expect(comic.title, contains('Sample Gallery Title'));
      expect(comic.cover, 'https://t.nhentai.net/galleries/123456/cover.jpg');
      expect(comic.tags['Tags'], contains('big breasts'));
      expect(comic.recommendations.single.id, '654321');
    });

    test('结构变体（属性顺序/单引号/附加属性）均成功', () async {
      for (final html in [
        '<html><body><div class="cover" id="cover"><a href="/g/1/1/"><img src="https://t.nhentai.net/g/1/cover.jpg"></a></div>'
            '<h1 class="title"><span>Title</span></h1>'
            '<div class="tag-container">Tags: <span class="name">x</span></div></body></html>',
        "<html><body><div id='cover' class='cover'><a href='/g/1/1/'><img src='https://t.nhentai.net/g/1/cover.jpg'></a></div>"
            "<h1 class='title'><span>Title</span></h1>"
            "<div class='tag-container'>Tags: <span class='name'>x</span></div></body></html>",
        '<html><body><div id="cover" class="cover" data-v-x="1"><a href="/g/1/1/"><img src="https://t.nhentai.net/g/1/cover.jpg"></a></div>'
            '<h1 class="title" data-v-x="1"><span>Title</span></h1>'
            '<div class="tag-container" data-v-x="1">Tags: <span class="name">x</span></div></body></html>',
      ]) {
        final res = await _networkFor(html).getComicInfo('1');
        expect(res.error, isFalse, reason: res.errorMessage ?? '');
        expect(res.data.title, 'Title');
      }
    });
  });

  group('getComicInfo 非目标页 → parse + hint，future 完成不抛', () {
    test('年龄门', () async {
      final res = await _networkFor(_ageGateHtml).getComicInfo('12345');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiAgeGate);
      expect(res.statusCode, 200);
      final log = _requireLogWith('NH Detail', 'kind=ageGate');
      expect(log, contains('head='));
      expect(log, contains('len='));
    });

    test('Cloudflare 挑战', () async {
      final res = await _networkFor(_challengeHtml).getComicInfo('12345');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiChallenge);
      final log = _requireLogWith('NH Detail', 'kind=challenge');
      expect(log, contains('head='));
    });

    test('未知页面', () async {
      final res = await _networkFor(_unknownHtml).getComicInfo('12345');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiStructureChanged);
      _requireLogWith('NH Detail', 'kind=unknownPage');
    });

    test('future 完成不抛异常（分类错误不逃逸）', () async {
      await expectLater(
        _networkFor(_ageGateHtml).getComicInfo('12345'),
        completes,
      );
    });
  });

  group('getComicInfo 安全解析（缺字段不崩）', () {
    test('缺 h1.title → structureChanged', () async {
      final res = await _networkFor(_detailHtml(title: false))
          .getComicInfo('123456');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiStructureChanged);
      final log = _requireLogWith('NH Detail', 'kind=structureChanged');
      expect(log, contains('head='));
    });

    test('封面 img 缺 src → structureChanged', () async {
      final res = await _networkFor(_detailHtml(coverSrc: false))
          .getComicInfo('123456');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiStructureChanged);
      _requireLogWith('NH Detail', 'kind=structureChanged');
    });

    test('缺 #cover / 缺 tag-container → 分类为未知页（中文 hint，不抛）', () async {
      for (final html in [
        _detailHtml(coverElement: false),
        _detailHtml(tagContainer: false),
      ]) {
        final res = await _networkFor(html).getComicInfo('123456');
        expect(res.error, isTrue);
        expect(res.errorCode, ResErrorCode.parse);
        expect(res.errorMessage, OnlineSourceErrorHints.nhentaiStructureChanged);
        _requireLogWith('NH Detail', 'kind=unknownPage');
      }
    });

    test('tag-container 取不到分组名时跳过该组，整页仍成功', () async {
      final res = await _networkFor(_detailHtml(brokenTagGroup: true))
          .getComicInfo('123456');
      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      // 正常组（Tags）照常收集；取不到组名的孤立组被跳过，不产生空 key。
      expect(res.data.tags['Tags'], contains('big breasts'));
      expect(res.data.tags.containsKey(''), isFalse);
      expect(res.data.tags.containsKey('orphan'), isFalse);
    });

    test('空 id 随机路径缺 h3#gallery_id → structureChanged', () async {
      final res = await _networkFor(_detailHtml()).getComicInfo('');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiStructureChanged);
      _requireLogWith('NH Detail', 'kind=structureChanged');
    });

    test('空 id 随机路径有 h3#gallery_id → 成功', () async {
      final res =
          await _networkFor(_detailHtml(galleryId: true)).getComicInfo('');
      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data.id, '777888');
    });

    test('推荐区结构异常只跳过坏条目，整页仍成功', () async {
      final res = await _networkFor(_detailHtml(
        extraGallery:
            '<div class="gallery"><a href="/g/333/">no image here</a><div class="caption">Bad</div></div>',
      )).getComicInfo('123456');
      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data.recommendations.map((c) => c.id), ['222']);
    });
  });

  group('getImages 分类与安全解析', () {
    test('正常读图页返回全部图片 URL', () async {
      final res = await _networkFor(_readerHtml).getImages('123456');
      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      expect(res.data, [
        'https://i.nhentai.net/galleries/123456/1.jpg',
        'https://i.nhentai.net/galleries/123456/2.jpg',
      ]);
    });

    test('年龄门', () async {
      final res = await _networkFor(_ageGateHtml).getImages('123456');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiAgeGate);
      _requireLogWith('NH Reader', 'kind=ageGate');
    });

    test('Cloudflare 挑战', () async {
      final res = await _networkFor(_challengeHtml).getImages('123456');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiChallenge);
      _requireLogWith('NH Reader', 'kind=challenge');
    });

    test('未知页面', () async {
      final res = await _networkFor(_unknownHtml).getImages('123456');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiStructureChanged);
    });

    test('有 #image-container 但缺 media_id script → 分类未知页，不抛', () async {
      final res = await _networkFor(
        '<html><body><div id="image-container"><a><img src="https://i.nhentai.net/galleries/1/1.jpg"></a></div></body></html>',
      ).getImages('1');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiStructureChanged);
      _requireLogWith('NH Reader', 'kind=unknownPage');
    });

    test('media_id script 不是预期 JSON → structureChanged', () async {
      final res = await _networkFor(
        '<html><body><div id="image-container"><a><img src="https://i.nhentai.net/galleries/1/1.jpg"></a></div>'
        '<script>{"media_id":1,"body":"not-json"}</script></body></html>',
      ).getImages('1');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiStructureChanged);
      _requireLogWith('NH Reader', 'kind=structureChanged');
    });

    test('缺 #image-container > a > img[src] → structureChanged', () async {
      final res = await _networkFor(
        '<html><body><div id="image-container"><a></a></div>'
        '<script>{"media_id":1,"body":"{\\"pages\\":[{\\"path\\":\\"galleries/1/1.jpg\\"}]}"}</script></body></html>',
      ).getImages('1');
      expect(res.error, isTrue);
      expect(res.errorCode, ResErrorCode.parse);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiStructureChanged);
    });
  });
}
