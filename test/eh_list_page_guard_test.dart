/// 列表请求的"非预期页面"前置识别的**端到端**回归（计划 004 阶段二）。
///
/// 纯函数分类器（含论坛域 / remoteapi / `?poni=no` 三种落点）在
/// `eh_list_replay_test.dart` 已单独覆盖：那些落点难以用 HttpClientAdapter
/// 伪造，因为 dio 的 `realUri` 取自 `redirects.last.location`，而替身适配器
/// 只回一个 200 就是"无重定向"。这里锁的是**接线**——`getGalleries` →
/// `requestWithUri(requireListPage: true)` → 错误码分类必须真的走到，
/// 否则"登录态失效"依然会在界面上显示成"页面结构已变化"。
///
/// 用 `dioFactoryOverride` 挂替身回放，不联网。
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:sqlite3/open.dart';

/// `App.init` 即便传了 `dataPathOverride` 也仍要先解析 cachePath
/// （`getApplicationCacheDirectory`），没有这个替身会在 `setUpAll` 就抛
/// `MissingPluginException`，测试体一条都跑不到。
class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

/// 返回固定响应体 / 状态码的替身适配器。
class _FixedWire implements HttpClientAdapter {
  _FixedWire(this.body, {this.statusCode = 200});

  final String body;
  final int statusCode;

  @override
  Future<ResponseBody> fetch(
    RequestOptions request,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) async =>
      ResponseBody.fromString(
        this.body,
        statusCode,
        headers: {
          Headers.contentTypeHeader: ['text/html; charset=utf-8']
        },
      );

  @override
  void close({bool force = false}) {}
}

/// 与真实站点同形：`<table class="itg gltc">` 下直接是 `<tr>`（无 tbody），
/// 首行是表头行，**第 4 格带 `glhide`**。
///
/// **表头行与数据行都必须按实测形态摆**（022 的教训）：真实表头是
/// `<tr><th></th><th>Published</th><th>Title</th><th class="glhide">Uploader</th></tr>`，
/// 而真实**数据行**的第 4 格同样带 `class="gl4c glhide"`（站点用它隐藏"上传者"列）。
/// 旧的 `_realShapeListPage` 把 `glhide` 只挂在表头 `<th>` 上、数据行一个都不带，
/// 于是"用 `querySelector('.glhide')` 判表头"这个缺陷在本文件里**永远测不出来**——
/// 夹具与实现共享了同一个错误假设。
///
/// **夹具带真实页壳**：真实搜索页是 6 万字符量级（零结果页也有 5398 字符）。
/// 分类器已不再按长度判登录（长度只作"HTML 壳下限"的辅助条件），但夹具仍
/// 保持真实形态，避免测试夹具与分类器判据共享同一个错误假设。
///
/// 注意本夹具含 `<div id="gdt">Search results for "test"</div>`：`#gdt`
/// **不是**详情页专属（实测列表页也有该结果标题容器），分类器只把 `#gn`
/// 当作详情页标题。这条用例同时锁住该口径。
final String _realShapeListPage = '''
<html><head><title>Search Results</title></head><body>
<div id="nb"><div id="logo"><a href="/"><img src="https://ehgt.org/logo.png"></a></div>
<div id="searchbox"><form><input name="f_search"><input type="submit" value="Search"></form></div>
<div id="nbar">${'<a href="/">Home</a><a href="/favorites.php">Favorites</a><a href="/watched">Watched</a>' * 8}</div>
</div>
<div id="gd"><div id="gdt">Search results for "test"</div></div>
<table class="itg gltc">
<tr><th></th><th>Published</th><th>Title</th><th class="glhide">Uploader</th></tr>
<tr class="gtr0">
  <td class="gl1c glcat"><div class="cs">Doujinshi</div></td>
  <td class="gl2c"><div class="glthumb"><a href="/g/1/aaaa/"><div><img src="https://ehgt.org/1.jpg"></div></a></div></td>
  <td class="gl3c glname"><a href="/g/1/aaaa/"><div><div class="glink">回放标题</div></div></a></td>
  <td class="gl4c glhide"><div><a href="/uploader/xyz">uploader</a></div><div>12 pages</div></td>
  <td class="gl5c"><div>2026-01-01 00:00</div><div class="ir" style="background-position:0px -1px;"></div></td>
</tr>
</table>
<table class="ptt"><tr><td><a href="/?p=1">1</a></td><td><a href="/?p=2">2</a></td></tr></table>
<div id="footer">${'<p>e-hentai.org — gallery index. Powered by the E-Hentai codebase. This site does not host any files.</p>' * 12}</div>
</body></html>
''';

/// 站点把容器类名整体换掉（`table.itg` → `table.newlist`）。
///
/// 结构判据（P7）与解析器的容器探测都依赖 `table.itg` / `div.gl1t` /
/// `table.ptt`，所以这里**一个都不能出现**；页型靠 P15（长正文、无结构）
/// 落到 normal，再由解析器的文档级链接判据报 parse。夹具必须保持真实页壳，
/// 否则会先撞上分类器 P14（正文壳下限）而测不到解析分支。
final String _renamedContainerPage = '''
<html><head><title>Search Results</title></head><body>
<div id="nb"><div id="logo"><a href="/"><img src="https://ehgt.org/logo.png"></a></div>
<div id="searchbox"><form><input name="f_search"><input type="submit" value="Search"></form></div>
<div id="nbar">${'<a href="/">Home</a><a href="/favorites.php">Favorites</a><a href="/watched">Watched</a>' * 8}</div>
</div>
<div id="gd"><div id="gdt">Search results for "test"</div></div>
<table class="newlist">
<tr><th>Title</th><th>Uploader</th></tr>
<tr>
  <td><a href="/g/5000001/0a0b0c0d/"><div class="glink">改版后的标题 1</div></a></td>
  <td>uploader1</td>
</tr>
<tr>
  <td><a href="/g/5000002/0a0b0c0e/"><div class="glink">改版后的标题 2</div></a></td>
  <td>uploader2</td>
</tr>
</table>
<div id="footer">${'<p>e-hentai.org — gallery index. Powered by the E-Hentai codebase. This site does not host any files.</p>' * 12}</div>
</body></html>
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late List<String> originalSettings;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    root = Directory.systemTemp.createTempSync('eh_list_guard_');
    PathProviderPlatform.instance = _Paths(root.path);
    await App.init(dataPathOverride: '${root.path}/data');
    originalSettings = List<String>.of(appdata.settings);
    // 显式选表站，避免依赖运行环境的历史设置值。
    appdata.settings[20] = '0';
  });

  tearDownAll(() async {
    EhNetwork().dioFactoryOverride = null;
    EhNetwork().cookieJar.dispose();
    appdata.settings = originalSettings;
    PathProviderPlatform.instance = originalPaths;
    await root.delete(recursive: true);
  });

  tearDown(() => EhNetwork().dioFactoryOverride = null);

  test('短的非登录正文 → network，且文案不含"登录"（不再误判登录失效）',
      () async {
    // 注意不能用完全空的 body：那条路径在更早的 `data.isEmpty` 分支就被
    // 抛成 network 错误（上游既有行为），走不到分类器。这里用"非空但过短"
    // 覆盖真正的分类分支。
    //
    // 旧行为：`:336` 的 `body.length < 2048 → loginRequired` 让任何短响应
    // 都显示"未登录或登录已失效"。长度不是登录证据——真实的登录失效由
    // `bounce_login.php` 落点与登录表单签名接住。
    EhNetwork().dioFactoryOverride = (_) => Dio()
      ..httpClientAdapter = _FixedWire('<html>short</html>');
    final res =
        await EhNetwork().getGalleries('https://e-hentai.org/?f_search=test');
    expect(res.error, isTrue);
    expect(res.errorCode, ResErrorCode.network,
        reason: res.errorMessage ?? '');
    expect(res.errorMessage, isNot(contains('登录')));
  });

  test('403 非列表页 → 明确错误，绝不再是 parse"结构已变化"', () async {
    EhNetwork().dioFactoryOverride = (_) => Dio()
      ..httpClientAdapter =
          _FixedWire('<html><body>denied</body></html>', statusCode: 403);
    final res =
        await EhNetwork().getGalleries('https://e-hentai.org/?f_search=test');
    expect(res.error, isTrue);
    expect(res.errorCode, isNot(ResErrorCode.parse));
  });

  test('真实形态列表页仍正常返回条目（守卫不过度拦截）', () async {
    // 夹具的数据行带 `td.gl4c.glhide`：若解析器又把"行内有 .glhide"当成表头，
    // 这一行会在 rawRowCount++ 之前被跳过 → galleries=0 且 isParseFailure=true，
    // 本用例随即失败。这就是 022 缺陷被本文件漏掉的原因已补上。
    EhNetwork().dioFactoryOverride = (_) => Dio()
      ..httpClientAdapter = _FixedWire(_realShapeListPage);
    final res =
        await EhNetwork().getGalleries('https://e-hentai.org/?f_search=test');
    expect(res.error, isFalse, reason: res.errorMessage ?? '');
    expect(res.data.galleries, hasLength(1));
    expect(res.data.galleries.single.title, '回放标题');
    // 数据行确实被当作数据行读完——且**字段取自那个带 glhide 的格子**：
    // 上传者与页数都在 `td.gl4c.glhide` 内部。旧实现把这一格的存在当成
    // "整行是表头"，该行会被静默丢弃，上面两条断言同时崩。
    expect(res.data.galleries.single.uploader, 'uploader');
    expect(res.data.galleries.single.pages, 12);
  });

  test('容器类名被整体换掉 → 文档级判据报 parse，不静默显示空结果', () async {
    // 落点分类器对长正文、无列表结构的页面返回 normal（P15），解析器因此
    // 拿到页面；此时前两条判据同时失效，只有新增的第三条能报出真改版。
    EhNetwork().dioFactoryOverride = (_) => Dio()
      ..httpClientAdapter = _FixedWire(_renamedContainerPage);
    final res =
        await EhNetwork().getGalleries('https://e-hentai.org/?f_search=test');
    expect(res.error, isTrue);
    expect(res.errorCode, ResErrorCode.parse, reason: res.errorMessage ?? '');
  });
}
