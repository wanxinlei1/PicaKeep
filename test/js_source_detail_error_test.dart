// JS 源详情加载失败：**必须如实告诉用户「源的哪一步坏了」**。
//
// ## 背景（2026-12-12 真机日志）
//
// ```
// [ERROR] [JS源] wnacg 详情失败：DioException … Network is unreachable
// [ERROR] [JS源] wnacg 详情失败：TypeError: cannot read property 'text' of null
//                                 at loadInfo (<wnacg>:640:34)
// [WARNING] [OnlineComic] detail load failed: raw=JS 源详情为空，请检查源配置
// ```
//
// 两条真实原因完全不同的失败被压成同一句「详情为空」；映射层因为没有
// errorCode/statusCode，落进「双空 → network」兜底，界面标题写成
// 「网络连接失败」——把「源没做空值检查」谎报成网络问题。
//
// ## 这个文件锁什么
//
// 1. `JsSourceRuntime.detail()` 不再吞异常：能力缺失 → null；执行失败 → 抛原始异常；
//    返回值不是对象 → 抛（不能伪装成「没有详情能力」）。
// 2. `jsDetailFailureFromError` 的分类表：网络 / 解析（TypeError）/ 401·403 /
//    其它 HTTP / 其它脚本异常，以及**原始异常文本必须保留**（截断可）。
// 3. 端到端：`JsComicPage.loadData()` → `Res` 三个通道 →
//    `describeOnlineSourceError`，用户看到的中文标题/正文/按钮/诊断字段。
//
// ## 为什么用假宿主而不是真引擎
//
// `flutter_qjs` 的原生库在 `flutter test` 里加载不了（缺 DLL，同
// `js_comic_page_parity_test.dart` 的说明）。这里要验证的是**异常分类与文案**，
// 与 JS 执行无关，覆写 `hasPath` / `callPath` 即可。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/dispatch.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/components/bounded_comic_preview.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error_hints.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/js_comic_page.dart';

const String _jsKey = 'wnacg_detail_test';

/// 真机日志里的三种原始异常文本（逐字取自用户提供的日志）。
const String _networkErrorText =
    'Bad state: 网络请求失败：DioException [connection error]: The connection '
    'errored: Connection failed This indicates an error which most likely '
    'cannot be solved by the library.\n'
    'Error: SocketException: Connection failed (OS Error: Network is '
    'unreachable, errno = 101), address = wnacg.com, port = 443';

const String _typeErrorText =
    "TypeError: cannot read property 'text' of null\n"
    '    at loadInfo (<wnacg>:640:34)';

const String _status403Text = 'Error: Invalid Status Code 403';

/// 模拟 qjs 抛出的 JS 异常：`toString()` 就是 JS 侧的消息（与 JSError 一致）。
class _JsThrownError implements Exception {
  const _JsThrownError(this.text);

  final String text;

  @override
  String toString() => text;
}

/// 可控的假宿主：`hasPath` / `callPath` 由用例决定。
class _FakeDetailHost extends JsEngineHost {
  _FakeDetailHost({this.hasLoadInfo = true, this.result})
      : super(sourceKey: _jsKey);

  /// `comic.loadInfo` 是否存在（false = 源没实现该能力）。
  final bool hasLoadInfo;

  /// 调用结果；抛错 / 返回值都通过它表达（null = 返回空对象）。
  final Object? Function()? result;

  final calls = <(String, List<Object?>)>[];
  int get callCount => calls.length;

  @override
  bool hasPath(String globalName, String path) => hasLoadInfo;

  @override
  Object? callPath(
    String globalName,
    String path, [
    List<Object?> args = const <Object?>[],
  ]) {
    calls.add((path, List<Object?>.of(args)));
    final invoke = result;
    if (invoke == null) return <String, dynamic>{};
    return invoke();
  }
}

JsSourceRuntime _runtime(_FakeDetailHost host) => JsSourceRuntime(
      record: JsSourceRecord(
        key: _jsKey,
        name: '绅士漫畫',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      ),
      host: host,
      store: JsSourceStore(Directory.systemTemp),
    );

/// 把 `loadData()` 的失败结果走一遍真实映射链（页面 → `Res` → 中文呈现）。
OnlineSourceError _describe(Res<dynamic> res) => describeOnlineSourceError(
      sourceKey: 'custom_js_$_jsKey',
      context: OnlineSourceErrorContext.detail,
      rawMessage: res.errorMessageWithoutNull,
      errorCode: res.errorCode,
      statusCode: res.statusCode,
      itemId: 'comic-1',
    );

/// 诊断详情里不允许出现的「空洞字段」写法（值为占位符，读者拿不到信息）。
void _expectDiagnosticsFilled(OnlineSourceError error) {
  expect(error.detail.contains('错误类型：未提供'), isFalse,
      reason: '诊断详情的错误类型必须给出中文分类，不能写「未提供」');
  expect(error.detail.contains('HTTP 状态：未知'), isFalse,
      reason: '提不到 HTTP 状态时写清「不适用（原因）」，不能写「未知」');
  expect(error.detail.contains('诊断地址：无'), isFalse,
      reason: '拿不到作品地址时如实说明，不能写「无」');
  expect(error.detail, contains('原始错误：'));
  expect(error.detail, contains('错误类型：'));
  expect(error.detail, contains('HTTP 状态：'));
  expect(error.detail, contains('来源：'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 预算器是进程级静态表（`budgetFor`），用例之间清掉，避免跨用例串味。
  tearDown(() => disposeBudget(_jsKey));

  group('本地标识和站点作品 ID', () {
    const sourceKey = 'custom_js_$_jsKey';
    const target = 'js:$sourceKey:412639';

    testWidgets('旧记录进详情、重试、预览只传站点 ID，读写进度仍用原 target', (tester) async {
      final host = _FakeDetailHost(result: () => <String, Object>{
        'title': '单本', 'thumbnails': <String>[],
      });
      final runtime = _runtime(host);
      final page = JsComicPage(runtime, target);
      final detail = (await page.loadData()).data;
      expect(host.calls.single.$1, 'comic.loadInfo');
      expect(host.calls.single.$2, ['412639']);
      expect(detail.id, '412639', reason: '源不返回 ID 时的 fallbackId 也必须正确');
      expect(page.id, '412639');
      expect(page.tag, JsComicPage(runtime, '412639').tag);
      expect((await page.loadData()).data.id, '412639');
      expect(host.calls.last.$2, ['412639']);
      expect(JsReadingData(runtime, detail).id, target);
      expect(page.buildLocalFavoriteItem(detail)!.target, target);

      await tester.pumpWidget(const SizedBox.shrink());
      final context = tester.element(find.byType(SizedBox));
      final preview = page.buildSectionAfterDescription(context, detail) as BoundedComicPreview;
      expect(preview.scope, page.tag);
      await preview.loadDocumentWithAbort!(preview.document.next!, StreamImageAbortSignal());
      expect(host.calls.last.$1, 'comic.loadThumbnails');
      expect(host.calls.last.$2, ['412639', null]);
    });

    test('损坏或指向另一来源的记录不会发请求', () async {
      final host = _FakeDetailHost();
      for (final input in ['', 'js:$sourceKey:', 'js:custom_js_other:412639']) {
        final res = await JsComicPage(_runtime(host), input).loadData();
        expect(res.error, isTrue);
        expect(res.errorMessage, contains('作品标识'));
      }
      expect(host.calls, isEmpty);
    });

    test('已下载的同号作品按源区分，历史优先匹配下载器的记录', () {
      final item = History(HistoryType(sourceKey.hashCode), DateTime(2026),
          '单本', '', '', 1, 5, target);
      final candidates = item.candidateDownloadIds();
      expect(candidates, contains(OnlineDownloadManager.jsDownloadId(sourceKey, '412639')));
      expect(candidates, isNot(contains(OnlineDownloadManager.jsDownloadId('custom_js_other', '412639'))));
      expect(candidates, isNot(contains('412639')));
      expect(candidates, contains(target));
      expect(item.page, 5);
    });
  });

  test('脚本抛出的敏感内容在诊断、复制文本和日志中脱敏，保留栈位置', () async {
    const marker = 'synthetic-private-value';
    const text = "$_typeErrorText\nCookie: example=$marker\nAuthorization: Bearer $marker\n"
        'https://example.invalid/?token=$marker';
    final host = _FakeDetailHost(result: () => throw const _JsThrownError(text));
    final res = await JsComicPage(_runtime(host), '412639').loadData();
    final error = _describe(res);
    expect(res.errorMessage, isNot(contains(marker)));
    expect(error.diagnosticText, isNot(contains(marker)));
    expect(error.diagnosticText, contains('at loadInfo (<wnacg>:640:34)'));
    expect(LogManager.logs.any((entry) => entry.content.contains(marker)), isFalse);
  });

  // ==========================================================
  // 1. runtime.detail：不吞异常
  // ==========================================================
  group('runtime.detail 不再把真实失败吞成 null', () {
    test('源没实现 comic.loadInfo → null（能力缺失，不是失败）', () async {
      final host = _FakeDetailHost(hasLoadInfo: false);
      final runtime = _runtime(host);

      expect(await runtime.detail('comic-1'), isNull);
      expect(host.callCount, 0, reason: '能力不存在时不该调引擎');
    });

    test('源抛 TypeError → 原样抛出，不返回 null（真机事故现场）', () async {
      final host = _FakeDetailHost(
        result: () => throw const _JsThrownError(_typeErrorText),
      );
      final runtime = _runtime(host);

      await expectLater(runtime.detail('comic-1'), throwsA(isA<_JsThrownError>()));
      // 关键：不是 null —— 否则上层只剩「详情为空」这种空话。
      expect(host.callCount, 1);
    });

    test('源返回不是对象 → 抛 StateError（违反契约，不能伪装成「没能力」）',
        () async {
      final host = _FakeDetailHost(result: () => 'not-an-object');
      final runtime = _runtime(host);

      await expectLater(
        runtime.detail('comic-1'),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('不是对象'),
        )),
      );
    });

    test('正常返回 Map → 解析成详情（成功路径未被改坏）', () async {
      final host = _FakeDetailHost(
        result: () => <String, dynamic>{'id': 'comic-1', 'title': '测试作品'},
      );
      final runtime = _runtime(host);

      final detail = await runtime.detail('comic-1');
      expect(detail, isNotNull);
      expect(detail!.id, 'comic-1');
      expect(detail.title, '测试作品');
    });
  });

  // ==========================================================
  // 2. 异常分类表（纯函数，逐类断言）
  // ==========================================================
  group('jsDetailFailureFromError 分类', () {
    test('网络不可达 → 网络提示，带 ResErrorCode.network', () {
      final failure = jsDetailFailureFromError(
        const _JsThrownError(_networkErrorText),
      );
      expect(failure.hint, OnlineSourceErrorHints.jsDetailNetworkUnreachable);
      expect(failure.statusCode, isNull);
      expect(failure.errorCode, ResErrorCode.network);
      // 原始文本保留（含地址和端口，才能判断是哪个站连不上）。
      expect(failure.rawText, contains('wnacg.com'));
      expect(failure.rawText, contains('Network is unreachable'));
    });

    test('TypeError（页面被改版 / 未登录）→ 解析失败提示', () {
      final failure = jsDetailFailureFromError(
        const _JsThrownError(_typeErrorText),
      );
      expect(failure.hint, OnlineSourceErrorHints.jsDetailScriptParseFailed);
      expect(failure.statusCode, isNull);
      expect(failure.errorCode, isNull);
      // 栈里必须保留源文件与行号：那是「源该修哪一行」的唯一线索。
      expect(failure.rawText, contains('at loadInfo (<wnacg>:640:34)'));
    });

    test('V8 措辞（Cannot read properties of null）同样归到解析失败', () {
      final failure = jsDetailFailureFromError(
        const _JsThrownError(
          "Cannot read properties of null (reading 'title')",
        ),
      );
      expect(failure.hint, OnlineSourceErrorHints.jsDetailScriptParseFailed);
    });

    test('403 → 被站点拒绝（可能需要登录），状态码提出 403', () {
      final failure = jsDetailFailureFromError(
        const _JsThrownError(_status403Text),
      );
      expect(failure.hint, OnlineSourceErrorHints.jsDetailAccessRejected);
      expect(failure.statusCode, 403);
      expect(failure.errorCode, ResErrorCode.accessDenied);
    });

    test('401 → 被站点拒绝，状态码 401 + loginRequired', () {
      final failure = jsDetailFailureFromError(
        const _JsThrownError('Login expired: Invalid Status Code: 401.'),
      );
      expect(failure.hint, OnlineSourceErrorHints.jsDetailAccessRejected);
      expect(failure.statusCode, 401);
      expect(failure.errorCode, ResErrorCode.loginRequired);
    });

    test('404 不写源专属提示：交给映射层的「作品不存在」分类', () {
      final failure = jsDetailFailureFromError(
        const _JsThrownError('Error: Invalid Status Code 404'),
      );
      expect(failure.hint, isNull);
      expect(failure.statusCode, 404);
    });

    test('5xx 同样交给映射层（HTTP 状态码是事实，不要两套文案）', () {
      final failure = jsDetailFailureFromError(
        const _JsThrownError('Error: Invalid Status Code 503'),
      );
      expect(failure.hint, isNull);
      expect(failure.statusCode, 503);
    });

    test('其它脚本异常（ReferenceError）→ 源执行失败 + 保留原文', () {
      final failure = jsDetailFailureFromError(
        const _JsThrownError('ReferenceError: foo is not defined'),
      );
      expect(failure.hint, OnlineSourceErrorHints.jsDetailScriptFailed);
      expect(failure.rawText, 'ReferenceError: foo is not defined');
    });

    test('栈里的行号/坐标不会被误当 HTTP 状态码', () {
      final failure = jsDetailFailureFromError(
        const _JsThrownError("TypeError: bad\n    at x (<a>:640:404)"),
      );
      expect(failure.statusCode, isNull,
          reason: '`:640:404` 里的 404 不是 HTTP 状态码');
    });

    test('超长原始文本被截断且标注，不静默丢弃', () {
      final long = 'TypeError: ${'x' * 3000}';
      final failure = jsDetailFailureFromError(_JsThrownError(long));
      expect(failure.rawText.length, lessThan(1200));
      expect(failure.rawText, contains('已截断'));
    });
  });

  // ==========================================================
  // 3. 端到端：loadData → Res → 中文标题/文案/按钮/诊断详情
  // ==========================================================
  group('JsComicPage.loadData 的真实原因 → 用户可见呈现', () {
    Future<Res<dynamic>> loadWith(Object? Function() result) {
      final runtime = _runtime(_FakeDetailHost(result: result));
      return JsComicPage(runtime, 'comic-1').loadData();
    }

    test('网络不可达：标题不再误导，正文给网络出路，原始文本在诊断里', () async {
      final res = await loadWith(() => throw const _JsThrownError(_networkErrorText));
      expect(res.error, isTrue);

      final error = _describe(res);
      expect(error.kind, OnlineSourceErrorKind.network);
      expect(error.variant, OnlineSourceErrorVariant.unreachable);
      expect(error.title, '网络不可达');
      expect(error.message, contains('检查网络或 VPN'));
      expect(error.actions, contains(OnlineSourceErrorAction.retry));
      // 主文案不许出现英文异常（计划 64 的硬约束）。
      expect(error.message.contains('SocketException'), isFalse);

      // 原始异常文本必须完整保留在诊断详情里，供复制给开发者。
      expect(error.detail, contains('SocketException'));
      expect(error.detail, contains('address = wnacg.com, port = 443'));
      expect(error.detail, contains('错误类型：网络错误'));
      expect(error.detail, contains('HTTP 状态：不适用（未收到 HTTP 响应）'));
      expect(error.detail, contains('诊断地址：该源未提供作品地址'));
      _expectDiagnosticsFilled(error);
    });

    test('TypeError：提示从搜索重开，不把解析异常当作登录失效',
        () async {
      final res = await loadWith(() => throw const _JsThrownError(_typeErrorText));

      final error = _describe(res);
      // ⚠️ 这正是本次要修的病：它**不是**网络错误。
      expect(error.kind, OnlineSourceErrorKind.sourceExecution);
      expect(error.variant, OnlineSourceErrorVariant.scriptParse);
      expect(error.title, '源加载失败');
      expect(error.message, contains('源解析页面失败'));
      expect(error.message, contains('从搜索结果重新打开'));
      expect(error.message, contains('更新'));
      expect(error.actions, isNot(contains(OnlineSourceErrorAction.login)));
      expect(error.actions, contains(OnlineSourceErrorAction.retry));
      expect(error.actions, contains(OnlineSourceErrorAction.copyDiagnostics));
      expect(error.message.contains('TypeError'), isFalse,
          reason: '英文异常只许出现在诊断详情');

      expect(error.detail, contains("cannot read property 'text' of null"));
      expect(error.detail, contains('at loadInfo (<wnacg>:640:34)'));
      expect(error.detail, contains('错误类型：源执行异常'));
      expect(error.detail, contains('HTTP 状态：不适用（源执行阶段失败）'));
      _expectDiagnosticsFilled(error);
    });

    test('403：标题「被站点拒绝」+ 可能需要登录 + 去登录 + HTTP 状态 403',
        () async {
      final res = await loadWith(() => throw const _JsThrownError(_status403Text));

      final error = _describe(res);
      expect(error.kind, OnlineSourceErrorKind.sourceRejected);
      expect(error.title, '被站点拒绝');
      expect(error.message, contains('可能需要登录'));
      expect(error.actions, contains(OnlineSourceErrorAction.login));
      expect(error.statusCode, 403);
      expect(error.detail, contains('HTTP 状态：403'));
      expect(error.detail, contains('错误类型：HTTP 错误'));
      expect(error.detail, contains('原始错误：Error: Invalid Status Code 403'));
      _expectDiagnosticsFilled(error);
    });

    test('404：标题「作品不存在」+ 可返回换一本', () async {
      final res = await loadWith(
        () => throw const _JsThrownError('Error: Invalid Status Code 404'),
      );

      final error = _describe(res);
      expect(error.kind, OnlineSourceErrorKind.notFound);
      expect(error.title, '作品不存在');
      expect(error.message, contains('下架'));
      expect(error.detail, contains('HTTP 状态：404'));
      _expectDiagnosticsFilled(error);
    });

    test('其它脚本异常：正文带原始错误摘要（不能只说「执行失败」）', () async {
      final res = await loadWith(
        () => throw const _JsThrownError('ReferenceError: foo is not defined'),
      );

      final error = _describe(res);
      expect(error.kind, OnlineSourceErrorKind.sourceExecution);
      expect(error.variant, OnlineSourceErrorVariant.none);
      expect(error.title, '源加载失败');
      expect(error.message, startsWith('源执行失败：'));
      expect(error.message, contains('ReferenceError: foo is not defined'));
      expect(error.detail, contains('错误类型：源执行异常'));
      _expectDiagnosticsFilled(error);
    });

    test('源没实现 comic.loadInfo：标题「源不支持详情」，不报网络问题', () async {
      final runtime = _runtime(_FakeDetailHost(hasLoadInfo: false));
      final res = await JsComicPage(runtime, 'comic-1').loadData();

      final error = _describe(res);
      expect(error.kind, OnlineSourceErrorKind.sourceExecution);
      expect(error.variant, OnlineSourceErrorVariant.capabilityMissing);
      expect(error.title, '源不支持详情');
      expect(error.message, contains('comic.loadInfo'));
      // 引擎都不该被调用：能力探测就结束了。
      expect(res.errorCode, ResErrorCode.unsupported);
    });

    test('成功路径不受影响：仍有数据、无错误', () async {
      final res = await loadWith(
        () => <String, dynamic>{'id': 'comic-1', 'title': '测试作品'},
      );
      expect(res.error, isFalse);
      expect(res.dataOrNull?.title, '测试作品');
    });
  });

  // ==========================================================
  // 4. 页面级：用户真正看到的标题/正文（走完基类错误视图）
  // ==========================================================
  group('JsComicPage 错误视图：标题不再误导', () {
    Future<void> pumpErrorPage(WidgetTester tester, Object? Function() result) async {
      final runtime = _runtime(_FakeDetailHost(result: result));
      await tester.pumpWidget(
        MaterialApp(home: JsComicPage(runtime, 'comic-1')),
      );
      // 首帧是骨架屏；加载在异步任务里完成，pump 两次让它落到错误态。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('TypeError → 标题「源加载失败」，绝不出现「网络连接失败」',
        (tester) async {
      await pumpErrorPage(tester, () => throw const _JsThrownError(_typeErrorText));

      expect(find.text('源加载失败'), findsOneWidget);
      expect(find.text('网络连接失败'), findsNothing);
      expect(find.text('重试'), findsOneWidget);
      // 原始英文栈只能出现在折叠的诊断详情里。
      expect(find.textContaining('cannot read property'), findsNothing);
      await tester.tap(find.text('诊断详情'));
      await tester.pumpAndSettle();
      expect(find.textContaining('cannot read property'), findsOneWidget);
      expect(find.textContaining('错误类型：源执行异常'), findsOneWidget);
      expect(find.textContaining('HTTP 状态：不适用（源执行阶段失败）'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('网络不可达 → 标题「网络不可达」+ 正文给 VPN/网络建议', (tester) async {
      await pumpErrorPage(tester, () => throw const _JsThrownError(_networkErrorText));

      expect(find.text('网络不可达'), findsOneWidget);
      expect(find.textContaining('检查网络或 VPN'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('403 → 标题「被站点拒绝」+ 诊断详情写 HTTP 403', (tester) async {
      await pumpErrorPage(tester, () => throw const _JsThrownError(_status403Text));

      expect(find.text('被站点拒绝'), findsOneWidget);
      expect(find.textContaining('可能需要登录'), findsOneWidget);
      await tester.tap(find.text('诊断详情'));
      await tester.pumpAndSettle();
      expect(find.textContaining('HTTP 状态：403'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  // ==========================================================
  // 5. 其它源的既有分类不能被新逻辑抢走
  // ==========================================================
  group('其它源（jm / ehentai 等）错误路径不变', () {
    test('JM 解析失败仍是「页面结构无法识别」', () {
      final error = describeOnlineSourceError(
        sourceKey: 'jm',
        context: OnlineSourceErrorContext.detail,
        rawMessage: 'Failed to Parse Data: Null check operator used on a null value',
        errorCode: ResErrorCode.parse,
        itemId: '123',
      );
      expect(error.kind, OnlineSourceErrorKind.pageMismatch);
      expect(error.title, '页面结构无法识别');
      expect(error.detail, contains('Null check operator'));
      // 诊断字段同样不再写「未提供 / 未知」。
      _expectDiagnosticsFilled(error);
    });

    test('JM 404 仍是「作品不存在」且状态码照写', () {
      final error = describeOnlineSourceError(
        sourceKey: 'jm',
        context: OnlineSourceErrorContext.detail,
        rawMessage: 'Invalid Status Code: 404. Not found.',
        statusCode: 404,
        itemId: '123',
      );
      expect(error.kind, OnlineSourceErrorKind.notFound);
      expect(error.detail, contains('HTTP 状态：404'));
    });

    test('NH 年龄门提示仍是「需要年龄确认」（单行提示匹配未被多行约定改坏）',
        () {
      final error = describeOnlineSourceError(
        sourceKey: 'nhentai',
        context: OnlineSourceErrorContext.detail,
        rawMessage: OnlineSourceErrorHints.nhentaiAgeGate,
        statusCode: 200,
        itemId: '1',
      );
      expect(error.kind, OnlineSourceErrorKind.pageMismatch);
      expect(error.variant, OnlineSourceErrorVariant.ageGate);
      expect(error.title, '需要年龄确认');
    });
  });
}
