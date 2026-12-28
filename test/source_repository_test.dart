// venera 源仓库协议层（`foundation/source_repository.dart`）的专项测试（101 计划）。
//
// ## 覆盖什么
//
// 1. **协议解析**（`parseSourceRepository` / `SourceRepoEntry.tryParse`）：真实形态、
//    字段缺省、脏类型、缺 key / 重复 key、根不是数组——每条都是**防御性**的：
//    条目级坏数据丢弃，文档级结构不对才抛。
// 2. **下载地址拼接**（`resolveRepoSourceUrl`）：照抄 venera 的
//    `lastIndexOf("/")` 规则，重点覆盖三个分支（`index.json` 结尾 / 目录结尾 /
//    没有斜杠）以及 `file://`、裸域名这些边界。
// 3. **版本比较**（`compareSourceVersion`）：四段 / 两段 / 预发布 / 前导 v。
// 4. **检查更新三态**（`checkSourceUpdates`）：-1 网络错误 / 0 无更新 / N 个更新；
//    网络层用 `HttpClientAdapter` 假实现注入，**不联网**。
// 5. **仓库条目状态**（`repositoryEntryState` / `annotateRepository`）：已装 / 可更新 /
//    未安装三种标记。
// 6. **仓库地址落盘**：settings 231 槽的默认值 / 越界回落 / 写回。
//
// ## 为什么网络层用 fake adapter 而不是 mock Dio
//
// `fetchSourceRepository` 的判据全在「状态码 + 文本」上：2xx 才算成功、4xx/5xx 要
// 报错、空 body 要报错。用 `HttpClientAdapter` 假实现能同时把 HTTP 状态与 body
// 都造出来，测试走的是真实的 Dio 请求链路（拦截器、resolveStatus），只把
// socket 换掉——比 mock 掉整个 Dio 更接近生产路径。
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/foundation/source_repository.dart';

/// 一个按 URL 返回固定状态码 / body 的 Dio。
Dio _dioReturning({
  int status = 200,
  String body = '[]',
  Object? throwError,
  void Function(Uri uri)? onRequest,
}) {
  final dio = Dio();
  dio.httpClientAdapter = _FakeAdapter(
    status: status,
    body: body,
    throwError: throwError,
    onRequest: onRequest,
  );
  return dio;
}

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter({
    required this.status,
    required this.body,
    this.throwError,
    this.onRequest,
  });

  final int status;
  final String body;
  final Object? throwError;
  final void Function(Uri uri)? onRequest;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    onRequest?.call(options.uri);
    if (throwError != null) throw throwError!;
    return ResponseBody.fromString(
      body,
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.textPlainContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// 一段「真实形状」的仓库 JSON（字段按 venera `_ComicSourceListState` 反推）。
const String _sampleRepository = '''
[
  {"key": "alpha", "name": "Alpha 源", "version": "1.2.0", "fileName": "alpha.js"},
  {"key": "beta", "name": "Beta 源", "version": "0.9", "fileName": "beta.js",
   "description": "示例说明", "url": "https://cdn.example.com/beta-v9.js"},
  {"key": "gamma", "name": "Gamma", "version": "2.0.0", "fileName": "gamma.js"}
]
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    appdata.settings = Appdata().settings;
  });

  // ── 1. 协议解析 ────────────────────────────────────────────────────────
  group('仓库 JSON 解析（防御性）', () {
    test('真实形态：key / name / version / fileName / description / url 全解析', () {
      final entries = parseSourceRepository(_sampleRepository);
      expect(entries, hasLength(3));

      final alpha = entries[0];
      expect(alpha.key, 'alpha');
      expect(alpha.name, 'Alpha 源');
      expect(alpha.version, '1.2.0');
      expect(alpha.fileName, 'alpha.js');
      expect(alpha.description, isNull, reason: '缺 description 应为 null 而不是空串');
      expect(alpha.url, isNull, reason: '缺 url 时应由 fileName 拼下载地址');

      final beta = entries[1];
      expect(beta.description, '示例说明');
      expect(beta.url, 'https://cdn.example.com/beta-v9.js');
      expect(entries[2].displayName, 'Gamma');
    });

    test('缺 key 的条目整条丢弃，其余条目照常解析（坏一条不毁整份）', () {
      final entries = parseSourceRepository('''
[
  {"name": "没有 key", "version": "1.0", "fileName": "x.js"},
  {"key": "ok", "name": "有 key", "version": "1.0", "fileName": "ok.js"},
  "not-an-object",
  42
]
''');
      expect(entries.map((e) => e.key), ['ok']);
    });

    test('重复 key 只保留第一条（否则列表会出现两个不同的「安装」按钮）', () {
      final entries = parseSourceRepository('''
[
  {"key": "dup", "name": "第一份", "version": "1.0", "fileName": "a.js"},
  {"key": "dup", "name": "第二份", "version": "2.0", "fileName": "b.js"}
]
''');
      expect(entries, hasLength(1));
      expect(entries.single.name, '第一份');
    });

    test('字段类型脏（数字版本 / 对象描述 / 缺失文件名）不崩', () {
      final entries = parseSourceRepository('''
[
  {"key": "num", "name": "数字版本", "version": 1.2, "fileName": "num.js"},
  {"key": "obj", "name": {"nested": true}, "version": "1.0", "description": {"x": 1}},
  {"key": "nofile", "name": "没有文件名", "version": "1.0"}
]
''');
      expect(entries, hasLength(3));
      // JSON 数字版本退化成它的字符串形态（`toString()` 有意义）。
      expect(entries[0].version, '1.2');
      // 对象名 / 对象描述都当缺失处理，显示名退回 key。
      expect(entries[1].name, '');
      expect(entries[1].displayName, 'obj');
      expect(entries[1].description, isNull);
      expect(entries[2].fileName, '');
      // 没有文件名 → 没有可下载地址（不是拼出一个指向仓库首页的地址）。
      expect(entries[2].downloadUrl(kDefaultSourceListUrl), isNull);
    });

    test('根不是数组 / 不是合法 JSON → 抛 FormatException（不当成空仓库）', () {
      expect(() => parseSourceRepository('{"key":"x"}'),
          throwsA(isA<FormatException>()));
      expect(() => parseSourceRepository('not json at all'),
          throwsA(isA<FormatException>()));
      // 空数组是合法仓库（真的一个源都没有），不抛。
      expect(parseSourceRepository('[]'), isEmpty);
    });

    test('fileName 缺省时兼容 file / path 两种二手写法', () {
      final entries = parseSourceRepository('''
[
  {"key": "f", "version": "1", "file": "a.js"},
  {"key": "p", "version": "1", "path": "sub/b.js"}
]
''');
      expect(entries[0].fileName, 'a.js');
      expect(entries[1].fileName, 'sub/b.js');
    });
  });

  // ── 2. 下载地址拼接 ────────────────────────────────────────────────────
  group('下载地址拼接（venera lastIndexOf("/") 规则）', () {
    test('仓库地址以 index.json 结尾 → 取目录 + 文件名', () {
      expect(
        resolveRepoSourceUrl(
            'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/index.json',
            'jm.js'),
        'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/jm.js',
      );
    });

    test('仓库地址以目录斜杠结尾 → 不出现双斜杠', () {
      expect(
        resolveRepoSourceUrl('https://example.com/repo/', 'a.js'),
        'https://example.com/repo/a.js',
      );
    });

    test('没有任何斜杠（裸域名）→ 补一个分隔符', () {
      expect(resolveRepoSourceUrl('cdn.example.com', 'a.js'),
          'cdn.example.com/a.js');
    });

    test('末尾带斜杠的目录直接追加（不出现双斜杠）', () {
      expect(resolveRepoSourceUrl('https://example.com/repo/', 'a.js'),
          'https://example.com/repo/a.js');
    });

    test('末尾不带斜杠的地址：末段被当作"文件名"，结果与带斜杠写法**不同**', () {
      // ⚠️ 这是 venera 规则的**真实语义**，不是 bug：仓库地址的最后一段永远被视为
      // "文件名"（`.../index.json` 或 `.../repo` 都一样），所以 `.../repo` 会拼成
      // `.../a.js`。用户想要「目录」语义必须写末尾斜杠的地址。
      // 本仓当初想把两者统一，但那样会破坏 `index.json` 这种最常见的输入——
      // 所以保留 venera 语义，并在这里把差异钉死，免得以后又被"修"回去。
      expect(resolveRepoSourceUrl('https://example.com/repo', 'a.js'),
          'https://example.com/a.js');
      expect(resolveRepoSourceUrl('https://example.com/repo/index.json', 'a.js'),
          'https://example.com/repo/a.js',
          reason: '同一个目录用 index.json 写法配对，这才是用户实际会填的地址');
    });

    test('边界：空仓库地址只返回文件名；空文件名只返回仓库地址', () {
      expect(resolveRepoSourceUrl('', 'a.js'), 'a.js');
      expect(resolveRepoSourceUrl('https://example.com/index.json', ''),
          'https://example.com/index.json');
    });

    test('⚠️ 协议头里的斜杠不被当成目录分隔（老实现最容易踩的坑）', () {
      // 若只在原文上找最后一个斜杠、又不剥协议头，`https://` 的两个斜杠会在
      // 「没有路径」的地址上被误当目录；剥头后 lastSlash < 0 才会走到「裸域名」。
      expect(resolveRepoSourceUrl('https://example.com', 'a.js'),
          'https://example.com/a.js');
      expect(resolveRepoSourceUrl('http://h', 'a.js'), 'http://h/a.js');
      // 带路径时取的是**最后**一个斜杠，不是协议头的
      expect(resolveRepoSourceUrl('https://example.com/x/y', 'a.js'),
          'https://example.com/x/a.js');
    });

    test('file:// 之类非 http 地址仍给出形态正确的路径（下载层会再拒绝）', () {
      expect(resolveRepoSourceUrl('file:///repo/index.json', 'a.js'),
          'file:///repo/a.js');
    });

    test('条目自带 url 时优先用它；url 不是 http(s) 时回落到拼接', () {
      const explicit = SourceRepoEntry(
        key: 'k',
        name: 'K',
        version: '1',
        fileName: 'k.js',
        url: 'https://cdn.example.com/k-v1.js',
      );
      expect(explicit.downloadUrl(kDefaultSourceListUrl).toString(),
          'https://cdn.example.com/k-v1.js');

      const unusable = SourceRepoEntry(
        key: 'k',
        name: 'K',
        version: '1',
        fileName: 'k.js',
        url: 'javascript:alert(1)',
      );
      expect(unusable.downloadUrl('https://example.com/index.json').toString(),
          'https://example.com/k.js',
          reason: '非 http(s) 的 url 必须被忽略，否则会变成任意协议请求');
    });
  });

  // ── 3. 版本比较 ────────────────────────────────────────────────────────
  group('版本比较（compareSourceVersion）', () {
    test('同版本 / 大小比较 / 数字段按数值比', () {
      expect(compareSourceVersion('1.0.0', '1.0.0'), 0);
      expect(compareSourceVersion('1.10', '1.9'), greaterThan(0));
      expect(compareSourceVersion('1.0.6', '1.0.10'), lessThan(0));
    });

    test('四段 / 两段版本不抛错（AppUpdateVersion 会抛的形态）', () {
      expect(compareSourceVersion('1.0.6.1', '1.0.6'), greaterThan(0));
      expect(compareSourceVersion('1.2', '1.2.0'), 0,
          reason: '缺段按 0 补齐');
      expect(compareSourceVersion('1.2.1', '1.2'), greaterThan(0));
    });

    test('预发布低于正式版；前导 v 忽略', () {
      expect(compareSourceVersion('1.0.0-beta', '1.0.0'), lessThan(0));
      expect(compareSourceVersion('v1.1.0', '1.0.9'), greaterThan(0));
      expect(compareSourceVersion(' V2.0 ', '2.0'), 0);
    });

    test('空串是最低版本（仓库没写版本号时不会误判「有更新」）', () {
      expect(compareSourceVersion('', '1.0'), lessThan(0));
      expect(compareSourceVersion('1.0', ''), greaterThan(0));
      expect(compareSourceVersion('', ''), 0);
    });

    test('与 UI 层同名实现（components/source_actions.dart）口径一致', () {
      // 两份实现刻意不互相 import（foundation 不能依赖 components），所以这里用
      // 同一组样本把口径钉死：将来改一处必须两处同时改，否则这里会红。
      const samples = <(String, String, int)>[
        ('1.0.0', '1.0.0', 0),
        ('1.0.0', '1.0.1', -1),
        ('1.0.6.1', '1.0.6', 1),
        ('1.2', '1.2.0', 0),
        ('1.0.0-beta', '1.0.0', -1),
        ('v1.1.0', '1.0.9', 1),
      ];
      for (final (a, b, expected) in samples) {
        final actual = compareSourceVersion(a, b);
        final sign = actual == 0 ? 0 : (actual < 0 ? -1 : 1);
        expect(sign, expected, reason: 'compareSourceVersion("$a", "$b")');
      }
    });
  });

  // ── 4. 拉取与检查更新的三态 ────────────────────────────────────────────
  group('拉取仓库（HTTP 语义）', () {
    test('2xx 解析成功', () async {
      final entries = await fetchSourceRepository(
        'https://example.com/index.json',
        dio: _dioReturning(body: _sampleRepository),
      );
      expect(entries, hasLength(3));
    });

    test('4xx / 5xx / 空 body → 抛异常（不会被当成空仓库）', () async {
      // ⚠️ 非 2xx 抛的是 DioException 而不是 SourceRepositoryException：`logDio()`
      // 的 `MyLogInterceptor.onRequest` 会把 `validateStatus` 重置回 Dio 默认值，
      // 于是 4xx/5xx 在拦截器层就被抛出来（见 `fetchSourceRepository` 的注释）。
      // 对用户而言两者都是「拿不到仓库」：`checkSourceUpdates` 统一收敛成 -1。
      await expectLater(
        fetchSourceRepository('https://example.com/index.json',
            dio: _dioReturning(status: 404, body: 'not found')),
        throwsA(isA<DioException>()),
      );
      await expectLater(
        fetchSourceRepository('https://example.com/index.json',
            dio: _dioReturning(status: 500, body: 'server error')),
        throwsA(isA<DioException>()),
      );
      // 空 body 不能当成「空仓库」：那是把服务器故障说成「一个源都没有」。
      await expectLater(
        fetchSourceRepository('https://example.com/index.json',
            dio: _dioReturning(body: '   ')),
        throwsA(isA<SourceRepositoryException>()),
      );
    });

    test('检查更新遇到 4xx 也收敛成 -1（不把失败说成「没有更新」）', () async {
      final result = await checkSourceUpdates(
        installedVersions: const {'alpha': '1.0.0'},
        listUrl: 'https://example.com/index.json',
        dio: _dioReturning(status: 404, body: 'not found'),
      );
      expect(result.status, -1);
    });

    test('JSON 结构不对 → 抛 SourceRepositoryException（带原因）', () async {
      await expectLater(
        fetchSourceRepository('https://example.com/index.json',
            dio: _dioReturning(body: '{"oops": 1}')),
        throwsA(isA<SourceRepositoryException>()),
      );
    });
  });

  group('检查更新三态（checkSourceUpdates）', () {
    const repo = 'https://example.com/index.json';

    test('本机一个源都没有 → status 0，且不发请求', () async {
      var requested = 0;
      final result = await checkSourceUpdates(
        installedVersions: const {},
        listUrl: repo,
        dio: _dioReturning(onRequest: (_) => requested++),
      );
      expect(result.status, 0);
      expect(result.hasUpdates, isFalse);
      expect(requested, 0, reason: '没有可比的源就不该打扰网络');
    });

    test('网络错误 → status -1（venera 的「网络错误」）', () async {
      final result = await checkSourceUpdates(
        installedVersions: const {'alpha': '1.0.0'},
        listUrl: repo,
        dio: _dioReturning(throwError: DioException.connectionError(
            requestOptions: RequestOptions(path: repo),
            reason: 'offline')),
      );
      expect(result.status, -1);
      expect(result.isNetworkError, isTrue);
      expect(result.error, isNotNull);
    });

    test('全部已是最新 → status 0', () async {
      final result = await checkSourceUpdates(
        installedVersions: const {'alpha': '1.2.0', 'beta': '0.9'},
        listUrl: repo,
        dio: _dioReturning(body: _sampleRepository),
      );
      expect(result.status, 0);
      expect(result.updates, isEmpty);
    });

    test('有更新 → status = N，且带上「当前 → 新版本」与仓库下载地址', () async {
      final result = await checkSourceUpdates(
        // alpha 落后（1.0.0 < 1.2.0）、beta 已是最新、gamma 没装、不存在的 key 忽略。
        installedVersions: const {
          'alpha': '1.0.0',
          'beta': '0.9',
          'not-in-repo': '1.0.0',
        },
        listUrl: repo,
        dio: _dioReturning(body: _sampleRepository),
      );
      expect(result.status, 1);
      expect(result.hasUpdates, isTrue);
      expect(result.keys, ['alpha']);
      final info = result.updates['alpha']!;
      expect(info.currentVersion, '1.0.0');
      expect(info.nextVersion, '1.2.0');
      expect(info.entry.displayName, 'Alpha 源');
      // 条目没自带 url → 下载地址 = 仓库目录 + fileName。
      expect(info.entry.downloadUrl(repo).toString(),
          'https://example.com/alpha.js');
    });

    test('仓库版本「更低」不算更新（只升不降）', () async {
      final result = await checkSourceUpdates(
        installedVersions: const {'alpha': '9.9.9'},
        listUrl: repo,
        dio: _dioReturning(body: _sampleRepository),
      );
      expect(result.status, 0);
    });

    test('多条目可更新时 keys 稳定排序（提示框顺序不会每次随机）', () async {
      final result = await checkSourceUpdates(
        installedVersions: const {'gamma': '1.0', 'alpha': '0.1'},
        listUrl: repo,
        dio: _dioReturning(body: _sampleRepository),
      );
      expect(result.status, 2);
      expect(result.keys, ['alpha', 'gamma']);
    });
  });

  // ── 5. 条目状态与地址落盘 ──────────────────────────────────────────────
  group('仓库条目在本地安装索引里的状态', () {
    test('未安装 / 已装最新 / 已装但落后', () {
      const entry = SourceRepoEntry(
          key: 'k', name: 'K', version: '2.0', fileName: 'k.js');
      expect(repositoryEntryState(entry, const {}),
          RepositoryEntryState.notInstalled);
      expect(repositoryEntryState(entry, const {'k': '2.0'}),
          RepositoryEntryState.upToDate);
      expect(repositoryEntryState(entry, const {'k': '2.1'}),
          RepositoryEntryState.upToDate, reason: '本地比仓库新时也不该提示更新');
      expect(repositoryEntryState(entry, const {'k': '1.9'}),
          RepositoryEntryState.updatable);
    });

    test('annotateRepository 保持仓库顺序并带上本地版本', () {
      final entries = parseSourceRepository(_sampleRepository);
      final rows = annotateRepository(entries, const {'beta': '0.9'});
      expect(rows.map((r) => r.entry.key), ['alpha', 'beta', 'gamma']);
      expect(rows[0].isInstalled, isFalse);
      expect(rows[1].isInstalled, isTrue);
      expect(rows[1].installedVersion, '0.9');
      expect(rows[2].isUpdatable, isFalse);
    });
  });

  group('仓库地址落盘（settings 槽位）', () {
    test('槽位登记：231 是源仓库槽，且不再等于 kSettingsSlotCount - 1', () {
      // ⚠️ 本槽**不是最后一个槽**：108 计划把自定源排序放在 232 槽、布局随之
      // 从 232 扩到 233（版本章 '3' → '4'）。所以这里**不能**再断言
      // 「231 == kSettingsSlotCount - 1」——那条断言在布局扩容后必然失效。
      // 现在锁的是「槽位号稳定」+「索引在范围内」+「默认值仍是空串」。
      expect(kSourceRepositoryUrlSettingIndex, 231);
      expect(kSourceRepositoryUrlSettingIndex, lessThan(kSettingsSlotCount));
      expect(kSettingsSlotCount, 233);
      expect(kCurrentSettingsLayoutVersion, '4');
      expect(Appdata.defaultSettingsValues, hasLength(kSettingsSlotCount));
      expect(Appdata.defaultSettingsValues[kSourceRepositoryUrlSettingIndex], '',
          reason: '默认空串 = 用 venera 官方仓库');
    });

    test('空串 / 脏值 / 越界 → 回落官方仓库地址', () {
      expect(normaliseSourceListUrl(''), kDefaultSourceListUrl);
      expect(normaliseSourceListUrl(null), kDefaultSourceListUrl);
      expect(normaliseSourceListUrl('file:///etc/passwd'), kDefaultSourceListUrl);
      expect(normaliseSourceListUrl('不是地址'), kDefaultSourceListUrl);

      appdata.settings[kSourceRepositoryUrlSettingIndex] = '';
      expect(readSourceListUrl(), kDefaultSourceListUrl);
      appdata.settings[kSourceRepositoryUrlSettingIndex] = 'ftp://x/y.json';
      expect(readSourceListUrl(), kDefaultSourceListUrl);
      appdata.settings[kSourceRepositoryUrlSettingIndex] =
          'https://my.example.com/index.json';
      expect(readSourceListUrl(), 'https://my.example.com/index.json');
    });

    test('官方仓库地址与 venera 逐字一致', () {
      expect(kDefaultSourceListUrl,
          'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/index.json');
    });
  });
}
