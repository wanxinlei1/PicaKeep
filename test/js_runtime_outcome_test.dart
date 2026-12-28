// 「引擎取不到」的归因：把三种真相分清，并给出可执行的出路。
//
// ## 为什么这些用例值得存在
//
// 用户反馈「JS 源（如绅士漫画）提示未初始化，不知道是不是没登录的问题」。仓库里
// 的真实病根不是某一句文案，而是**一个 null 被当成三种答案**：
//   - 源根本没装 → 重试一万次也不会变；
//   - 这个版本的 QuickJS 不认识源文件里的语法 → 只能更新应用；
//   - 这次引擎没建起来（超时 / 偶发异常）→ 重试有意义。
// 过去三者被压成 `runtimeFor(...) == null`，于是登录页说「该源不支持账号密码登录」、
// 设置面板说「安装信息还没装载完成」、探索页说「初始化失败，请重试」。**每一句都
// 不像病因，也都给不出出路**——用户只能猜"是不是没登录"。
//
// 本文件锁三件事：
// 1. 归因器把三种结局分开，且确定性缺失**不给重试**；
// 2. 引擎语法不兼容能被识别（否则用户会一直点重试）；
// 3. 登录路径在引擎取不到时，**不再**误报「该源不支持账号密码登录」——
//    这正是 ehentai 这类「只声明网页登录、没有 account.login」的源最容易踩的坑。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';

/// 一个安装记录夹具：只填索引需要的字段。
JsSourceRecord _record(String key, {List<String> capabilities = const []}) =>
    JsSourceRecord(
      key: key,
      name: '测试源',
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
      declaredCapabilities: capabilities,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_js_outcome_');
  });

  tearDown(() async {
    JsSources.resetStoreForTesting();
    JsSources.index = <String, JsSourceRecord>{};
    if (await workspace.exists()) await workspace.delete(recursive: true);
  });

  group('looksLikeEngineIncompatibility：只认解析期语法，不把运行时错误算进去', () {
    test('QuickJS 不认识 class 语法 → 认定为引擎不兼容', () {
      final error = JsSourceError(
          "ehentai 执行 <ehentai> 失败：JSError: SyntaxError: unexpected token 'extends'");
      expect(looksLikeEngineIncompatibility(error), isTrue);
    });

    test('源里 JSON.parse 抛的 SyntaxError 不算引擎不兼容（那是源自己的逻辑，重装也没用）',
        () {
      final error = JsSourceError(
          'x 执行 <call search> 失败：JSError: SyntaxError: Unexpected token  in JSON at position 0');
      // 判据要求 QuickJS 的**解析期**措辞（"unexpected token '…'"）才命中，
      // `JSON.parse` 的错误虽然也含 SyntaxError，但不该把用户引向"更新应用"。
      expect(looksLikeEngineIncompatibility(error), isFalse);
    });

    test('普通故障（网络）不算不兼容', () {
      expect(looksLikeEngineIncompatibility(JsSourceError('请求超时')), isFalse);
      expect(looksLikeEngineIncompatibility(null), isFalse);
    });

    test('源请求未登记的设置项 → 认定为确定性缺失（init 会抛、引擎起不来）', () {
      // 现实触发点：jm.js / wnacg.js 在 `async init()` 里 loadSetting(...)，
      // 声明缺失时整个引擎建不起来 —— 这正是「未初始化」的一类真实来源。
      // 它不是暂时故障：重试/重启/换网络都不会补上那条设置声明。
      final error = JsSourceError(
          'wnacg 执行 <call init> 失败：JSError: StateError: '
          'Setting not found: refreshDomainsOnStart');
      expect(looksLikeEngineIncompatibility(error), isFalse,
          reason: '这是设置声明缺失，不是语法不兼容；出路是重装而不是更新应用');
      expect(looksLikeStaleSettingDeclaration(error), isTrue);
      expect(looksLikeStaleSettingDeclaration(StateError('boom')), isFalse);
      expect(looksLikeStaleSettingDeclaration(null), isFalse);
    });

    test('设置声明不一致的结局：给重新安装，且不给重试', () {
      const outcome = JsRuntimeUnavailable(
          '该源的设置声明与安装记录不一致（源请求了未登记的设置项），导致引擎无法初始化');
      expect(jsRuntimeOutcomeCanRetry(outcome), isFalse);
      final message = jsRuntimeFailureMessage(outcome);
      expect(message, contains('重新安装'));
    });
  });

  group('结局 → 用户文案与「能不能重试」', () {
    test('未安装：给重新安装，且不给重试', () {
      const outcome = JsRuntimeUnavailable('该 JS 源未安装（可能已被删除）');
      final canRetry = jsRuntimeOutcomeCanRetry(outcome);
      final message = jsRuntimeFailureMessage(outcome);
      expect(canRetry, isFalse, reason: '确定性缺失：重试是骗人的出路');
      expect(message, contains('重新安装'));
    });

    test('启动未完成：给重启，且允许重试', () {
      const outcome = JsRuntimeUnavailable('JS 源还没有装载（应用启动未完成）');
      expect(jsRuntimeOutcomeCanRetry(outcome), isTrue);
      expect(jsRuntimeFailureMessage(outcome), contains('重启'));
    });

    test('引擎语法不兼容：说更新应用，且不给重试', () {
      final outcome = JsRuntimeBuildFailed(
        cause: JsSourceError(
            "x 执行 <eval> 失败：JSError: SyntaxError: unexpected token 'class'"),
      );
      expect(outcome.isIncompatible, isTrue);
      expect(jsRuntimeOutcomeCanRetry(outcome), isFalse);
      final message = jsRuntimeFailureMessage(outcome);
      expect(message, contains('不支持的语法'));
      expect(message, contains('更新应用'));
    });

    test('暂时性建引擎失败：允许重试，也给重装这条兜底', () {
      final outcome = JsRuntimeBuildFailed(cause: StateError('boom'));
      expect(outcome.isIncompatible, isFalse);
      expect(jsRuntimeOutcomeCanRetry(outcome), isTrue);
      final message = jsRuntimeFailureMessage(outcome);
      expect(message, contains('稍后重试'));
      expect(message, contains('重新安装'));
    });

    test('还拿不到结局（FutureBuilder 首帧）：按暂态处理，不误报确定性结论', () {
      expect(jsRuntimeOutcomeCanRetry(null), isTrue);
      expect(jsRuntimeFailureMessage(null), isNotEmpty);
    });
  });

  group('JsSources.unusableReason：同步、不建引擎的「准备阶段」判据', () {
    test('未装载：如实说启动未完成', () {
      JsSources.resetStoreForTesting();
      final reason = JsSources.unusableReason('ehentai');
      expect(reason, isNotNull);
      expect(reason, contains('还没有装载'));
      expect(JsSources.canOpen('ehentai'), isFalse);
    });

    test('已装载但索引里没有该源：说「未安装」，而不是「初始化失败」', () async {
      await JsSources.load(dataPath: workspace, initJs: '');
      final reason = JsSources.unusableReason('ehentai');
      expect(reason, contains('未安装'));
    });

    test('索引里有该源：准备阶段不拦（引擎能不能建是另一层的事）', () async {
      await JsSources.load(dataPath: workspace, initJs: '');
      JsSources.index = <String, JsSourceRecord>{'ehentai': _record('ehentai')};
      expect(JsSources.unusableReason('ehentai'), isNull);
      expect(JsSources.canOpen('ehentai'), isTrue);
    });
  });

  group('acquireJsRuntime：把 null 拆成可行动的结局', () {
    test('未装载 / 未安装 → JsRuntimeUnavailable（不是 BuildFailed）', () async {
      JsSources.resetStoreForTesting();
      final outcome = await acquireJsRuntime('ehentai');
      expect(outcome, isA<JsRuntimeUnavailable>());
      final unavailable = outcome as JsRuntimeUnavailable;
      expect(unavailable.reason, contains('还没有装载'));
      // 「启动装载没跑完」是暂态：重启/等一等有意义，所以仍可重试。
      expect(unavailable.canRetry, isTrue);
    });

    test('索引有记录但源文件丢了 → 说「源文件缺失」，出路是重装', () async {
      await JsSources.load(dataPath: workspace, initJs: '');
      JsSources.index = <String, JsSourceRecord>{'ehentai': _record('ehentai')};
      final outcome = await acquireJsRuntime('ehentai');
      expect(outcome, isA<JsRuntimeUnavailable>());
      final unavailable = outcome as JsRuntimeUnavailable;
      expect(unavailable.reason, contains('源文件缺失'));
      expect(unavailable.remedy, contains('重新安装'));
      // 源文件缺失是「装坏了」，重试不会自己好。
      expect(unavailable.canRetry, isFalse);
    });
  });

  // ==========================================================================
  // 回归：引擎取不到时，登录路径**不能**误报「该源不支持账号密码登录」
  // ==========================================================================
  //
  // 这是用户「不知道是不是没登录的问题」的直接来源：
  // - 只有 `loginWithWebview` / `loginWithCookies` 的源（ehentai.js 就是），
  //   引擎取不到时两个 `hasPath` 探测都返回 false，登录页/提交处会得出
  //   「该源不支持账号密码登录」/「还没装载完成」这种**能力错误**的结论；
  // - 用户看到"不支持登录"，自然以为是自己没登录。
  group('引擎取不到 ≠ 登录方式不支持', () {
    late List<ComicSource> originalSources;

    setUp(() {
      originalSources = List<ComicSource>.of(ComicSource.sources);
      ComicSource.sources.clear();
    });

    tearDown(() {
      ComicSource.sources
        ..clear()
        ..addAll(originalSources);
    });

    Future<ComicSource> registerFakeJsSource(String jsKey) async {
      await JsSources.load(dataPath: workspace, initJs: '');
      JsSources.index = <String, JsSourceRecord>{
        jsKey: _record(jsKey, capabilities: const ['account', 'comic']),
      };
      ComicSource.refreshJsSourceRegistrations();
      return ComicSource.require('custom_js_$jsKey');
    }

    test('账密登录：引擎取不到时如实说原因，不说「不支持账号密码登录」', () async {
      final source = await registerFakeJsSource('ehentai');
      // 源文件缺失 → 引擎必然取不到（本用例正是要验这条路径的结论）。
      final result = await source.account!.login('user', 'pwd');
      expect(result.error, isTrue);
      final message = result.errorMessageWithoutNull;
      expect(message, isNot(contains('不支持账号密码登录')),
          reason: '引擎取不到是故障，不是"入口不对"；误报会让用户去排查登录方式');
      expect(message, contains('源文件缺失'));
      expect(message, contains('重新安装'));
    });
  });
}