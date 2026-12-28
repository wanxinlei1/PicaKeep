/// 在线源错误映射的契约测试（计划 64 · P0-1 / P0-2 / P0-9）。
///
/// 锁三件事：
/// 1. **分类优先级**：状态码 / 结构化错误码 / 网络层中文 hint 的判定顺序；
/// 2. **中文文案与行动集合**：用户看到的是「发生了什么 + 下一步做什么」，
///    原始英文栈只能进诊断详情，不能出现在主文案；
/// 3. **全源覆盖**：同一组失败对 nhentai / jm / picacg / ehentai / pixiv /
///    komiic 六个 sourceKey 都给出中文标题与行动，未登记诊断能力的源不冒出
///    「网页排查」按钮。
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error_hints.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_logic.dart';

const _englishStack = 'Null check operator used on a null value';
const _sixSources = <String>[
  'nhentai',
  'jm',
  'picacg',
  'ehentai',
  'pixiv',
  'komiic',
];

/// P1-4 登记了诊断 URL 的源。其余源（jm / picacg / komiic）必须保持无按钮，
/// 这是「未登记源行为不变」的防回归契约。
const _diagnosticSources = <String>{'nhentai', 'pixiv', 'ehentai'};

OnlineSourceError _describe({
  String sourceKey = 'nhentai',
  OnlineSourceErrorContext context = OnlineSourceErrorContext.detail,
  String rawMessage = 'something went wrong',
  ResErrorCode? errorCode,
  int? statusCode,
  String? itemId = '12345',
}) =>
    describeOnlineSourceError(
      sourceKey: sourceKey,
      context: context,
      rawMessage: rawMessage,
      errorCode: errorCode,
      statusCode: statusCode,
      itemId: itemId,
    );

OnlineSourceError _fromExplore(
  ExploreErrorCode code, {
  int? statusCode,
  String message = '列表加载失败',
  OnlineSourceErrorContext context = OnlineSourceErrorContext.list,
  String? itemId,
}) =>
    onlineSourceErrorFromExplore(
      sourceKey: 'nhentai',
      error: ExploreError(code, message, statusCode: statusCode),
      context: context,
      itemId: itemId,
    );

void main() {
  group('分类优先级（§4.1 P0-1）', () {
    test('404 + 详情 → notFound', () {
      expect(
        _describe(statusCode: 404).kind,
        OnlineSourceErrorKind.notFound,
      );
    });

    test('404 + 阅读 → notFound', () {
      expect(
        _describe(
          context: OnlineSourceErrorContext.reader,
          statusCode: 404,
        ).kind,
        OnlineSourceErrorKind.notFound,
      );
    });

    test('404 + 列表 → endpointInvalid', () {
      expect(
        _describe(
          context: OnlineSourceErrorContext.list,
          statusCode: 404,
        ).kind,
        OnlineSourceErrorKind.endpointInvalid,
      );
    });

    test('404 + 接口 → endpointInvalid', () {
      expect(
        _describe(
          context: OnlineSourceErrorContext.api,
          statusCode: 404,
        ).kind,
        OnlineSourceErrorKind.endpointInvalid,
      );
    });

    test('401（状态码）→ loginRequired', () {
      expect(
        _describe(statusCode: 401).kind,
        OnlineSourceErrorKind.loginRequired,
      );
    });

    test('loginRequired（错误码）→ loginRequired', () {
      expect(
        _describe(errorCode: ResErrorCode.loginRequired).kind,
        OnlineSourceErrorKind.loginRequired,
      );
    });

    test('403 → accessDenied（不得断言登录失效）', () {
      final error = _describe(statusCode: 403);
      expect(error.kind, OnlineSourceErrorKind.accessDenied);
      expect(error.message, contains('代理'));
      expect(error.message, contains('节点'));
      expect(error.message.contains('登录'), isFalse);
    });

    test('429 → rateLimited，且不提具体等待秒数', () {
      final error = _describe(statusCode: 429);
      expect(error.kind, OnlineSourceErrorKind.rateLimited);
      expect(error.title, '请求过于频繁');
      expect(RegExp(r'\d+\s*(秒|分钟)').hasMatch(error.message), isFalse);
    });

    test('400 → badRequest', () {
      expect(
        _describe(statusCode: 400).kind,
        OnlineSourceErrorKind.badRequest,
      );
    });

    test('422 → badRequest', () {
      expect(
        _describe(statusCode: 422).kind,
        OnlineSourceErrorKind.badRequest,
      );
    });

    test('5xx → network', () {
      expect(_describe(statusCode: 503).kind, OnlineSourceErrorKind.network);
    });

    test('errorCode accessDenied → accessDenied', () {
      expect(
        _describe(errorCode: ResErrorCode.accessDenied).kind,
        OnlineSourceErrorKind.accessDenied,
      );
    });

    test('errorCode parse 且无 hint → pageMismatch/none', () {
      final error = _describe(errorCode: ResErrorCode.parse);
      expect(error.kind, OnlineSourceErrorKind.pageMismatch);
      expect(error.variant, OnlineSourceErrorVariant.none);
      expect(error.title, '页面结构无法识别');
    });

    test('errorCode invalidArgument → badRequest', () {
      expect(
        _describe(errorCode: ResErrorCode.invalidArgument).kind,
        OnlineSourceErrorKind.badRequest,
      );
    });

    test('errorCode unsupported → endpointInvalid', () {
      expect(
        _describe(errorCode: ResErrorCode.unsupported).kind,
        OnlineSourceErrorKind.endpointInvalid,
      );
    });

    test('errorCode network → network', () {
      expect(
        _describe(errorCode: ResErrorCode.network).kind,
        OnlineSourceErrorKind.network,
      );
    });

    test('错误码与状态码都为空 → network（§4.1 第 11 条）', () {
      expect(
        _describe(rawMessage: _englishStack).kind,
        OnlineSourceErrorKind.network,
      );
    });

    test('未覆盖的状态码且无错误码 → unknown', () {
      final error = _describe(statusCode: 418, rawMessage: _englishStack);
      expect(error.kind, OnlineSourceErrorKind.unknown);
      expect(error.title, '加载失败');
    });

    test('ageGate hint 优先于状态码 → pageMismatch/ageGate', () {
      final error = _describe(
        rawMessage: OnlineSourceErrorHints.nhentaiAgeGate,
        errorCode: ResErrorCode.parse,
        statusCode: 404,
      );
      expect(error.kind, OnlineSourceErrorKind.pageMismatch);
      expect(error.variant, OnlineSourceErrorVariant.ageGate);
      expect(error.title, '需要年龄确认');
    });

    test('challenge hint → pageMismatch/challenge', () {
      final error = _describe(
        rawMessage: OnlineSourceErrorHints.nhentaiChallenge,
        errorCode: ResErrorCode.parse,
        statusCode: 200,
      );
      expect(error.kind, OnlineSourceErrorKind.pageMismatch);
      expect(error.variant, OnlineSourceErrorVariant.challenge);
      expect(error.title, '站点验证页');
    });

    test('structureChanged hint → pageMismatch/structureChanged', () {
      final error = _describe(
        rawMessage: OnlineSourceErrorHints.nhentaiStructureChanged,
        errorCode: ResErrorCode.parse,
        statusCode: 200,
      );
      expect(error.kind, OnlineSourceErrorKind.pageMismatch);
      expect(error.variant, OnlineSourceErrorVariant.structureChanged);
      expect(error.title, '页面结构无法识别');
    });

    test('legacyEndpoint hint → endpointUpgraded（先于 403 普通分支）', () {
      final error = _describe(
        rawMessage: OnlineSourceErrorHints.nhentaiLegacyEndpoint,
        errorCode: ResErrorCode.unsupported,
        statusCode: 403,
      );
      expect(error.kind, OnlineSourceErrorKind.endpointUpgraded);
      expect(error.title, '接口已升级');
    });
  });

  group('中文文案（主文案不得含英文栈）', () {
    test('notFound', () {
      final error = _describe(statusCode: 404);
      expect(error.title, '作品不存在');
      expect(error.message, contains('404'));
      expect(error.message, contains('删除'));
    });

    test('endpointInvalid', () {
      final error = _describe(
        context: OnlineSourceErrorContext.list,
        statusCode: 404,
      );
      expect(error.title, '接口不可用');
      expect(error.message, contains('应用'));
    });

    test('loginRequired', () {
      final error = _describe(statusCode: 401);
      expect(error.title, '需要登录');
      expect(error.message, contains('登录'));
    });

    test('endpointUpgraded', () {
      final error = _describe(
        rawMessage: OnlineSourceErrorHints.nhentaiLegacyEndpoint,
        statusCode: 403,
      );
      expect(error.title, '接口已升级');
      expect(error.message, contains('更新应用'));
    });

    test('badRequest', () {
      expect(_describe(statusCode: 400).title, '请求参数无效');
    });

    test('pageMismatch/none', () {
      final error = _describe(errorCode: ResErrorCode.parse);
      expect(error.message, contains('解析'));
      expect(error.message, contains('更新应用'));
    });

    test('network', () {
      final error = _describe(errorCode: ResErrorCode.network);
      expect(error.title, '网络连接失败');
      expect(error.message, contains('代理'));
    });

    test('unknown', () {
      final error = _describe(statusCode: 418, rawMessage: _englishStack);
      expect(error.title, '加载失败');
      expect(error.message.contains(_englishStack), isFalse);
    });

    test('英文原始栈只进诊断详情，不进主文案', () {
      final error = _describe(
        rawMessage: 'Failed to Parse Data: $_englishStack',
        errorCode: ResErrorCode.parse,
      );
      expect(error.message.contains('Null check operator'), isFalse);
      expect(error.message.contains('Failed to Parse Data'), isFalse);
      expect(error.detail, contains('Null check operator'));
      expect(error.diagnosticText, contains('Null check operator'));
    });

    test('中文原始文案（网络类）可直接作为正文', () {
      const chinese = '连接被中断（Connection reset）：到 nhentai.net 的连接被对端重置，'
          '可在设置里填写可用代理后重试。';
      final error = _describe(
        rawMessage: chinese,
        errorCode: ResErrorCode.network,
        itemId: null,
      );
      expect(error.kind, OnlineSourceErrorKind.network);
      expect(error.message, chinese);
    });

    test('英文网络原始文案被替换成通用中文正文', () {
      final error = _describe(
        rawMessage: 'The connection errored: Connection reset by peer',
        errorCode: ResErrorCode.network,
      );
      expect(error.message, isNot(contains('Connection reset')));
      expect(error.message, contains('网络'));
      expect(error.detail, contains('Connection reset'));
    });

    test('诊断详情包含原始文案/状态码/来源/作品/诊断地址', () {
      final error = _describe(statusCode: 404);
      expect(error.detail, contains('原始错误'));
      expect(error.detail, contains('404'));
      expect(error.detail, contains('nhentai'));
      expect(error.detail, contains('12345'));
      expect(error.detail, contains('https://nhentai.net/g/12345/'));
    });
  });

  group('行动集合', () {
    Set<OnlineSourceErrorAction> actionsOf(OnlineSourceError error) =>
        error.actions;

    test('notFound → 重试 + 网页排查 + 复制诊断', () {
      final actions = actionsOf(_describe(statusCode: 404));
      expect(actions, contains(OnlineSourceErrorAction.retry));
      expect(actions, contains(OnlineSourceErrorAction.openWebDiagnostics));
      expect(actions, contains(OnlineSourceErrorAction.copyDiagnostics));
    });

    test('endpointInvalid → 重试 + 网页排查(API 文档) + 复制诊断', () {
      final error = _describe(
        context: OnlineSourceErrorContext.list,
        statusCode: 404,
      );
      expect(error.diagnosticUrl, 'https://nhentai.net/api/v2/docs');
      expect(
          error.actions, contains(OnlineSourceErrorAction.openWebDiagnostics));
    });

    test('loginRequired → 去登录 + 重试 + 复制诊断，且无网页排查', () {
      final actions = actionsOf(_describe(statusCode: 401));
      expect(actions, contains(OnlineSourceErrorAction.login));
      expect(actions, contains(OnlineSourceErrorAction.retry));
      expect(actions, contains(OnlineSourceErrorAction.copyDiagnostics));
      expect(
        actions.contains(OnlineSourceErrorAction.openWebDiagnostics),
        isFalse,
      );
    });

    test('endpointUpgraded → 网页排查(API 文档) + 复制诊断（无重试）', () {
      final actions = actionsOf(
        _describe(
          context: OnlineSourceErrorContext.list,
          rawMessage: OnlineSourceErrorHints.nhentaiLegacyEndpoint,
          statusCode: 403,
        ),
      );
      expect(actions, contains(OnlineSourceErrorAction.openWebDiagnostics));
      expect(actions, contains(OnlineSourceErrorAction.copyDiagnostics));
      expect(actions.contains(OnlineSourceErrorAction.retry), isFalse);
    });

    test('rateLimited → 重试 + 复制诊断，无网页排查', () {
      final actions = actionsOf(_describe(statusCode: 429));
      expect(actions, contains(OnlineSourceErrorAction.retry));
      expect(actions, contains(OnlineSourceErrorAction.copyDiagnostics));
      expect(
        actions.contains(OnlineSourceErrorAction.openWebDiagnostics),
        isFalse,
      );
    });

    test('network → 重试 + 复制诊断，无网页排查', () {
      final actions = actionsOf(_describe(errorCode: ResErrorCode.network));
      expect(actions.contains(OnlineSourceErrorAction.openWebDiagnostics),
          isFalse);
    });

    test('ageGate → 重试 + 网页排查 + 去登录 + 复制诊断', () {
      final actions = actionsOf(
        _describe(
          rawMessage: OnlineSourceErrorHints.nhentaiAgeGate,
          statusCode: 200,
        ),
      );
      expect(actions, contains(OnlineSourceErrorAction.retry));
      expect(actions, contains(OnlineSourceErrorAction.login));
      expect(actions, contains(OnlineSourceErrorAction.openWebDiagnostics));
      expect(actions, contains(OnlineSourceErrorAction.copyDiagnostics));
    });

    test('未登记诊断能力的源：网页排查行动被移除', () {
      for (final sourceKey
          in _sixSources.where((key) => !_diagnosticSources.contains(key))) {
        for (final error in [
          _describe(sourceKey: sourceKey, statusCode: 404),
          _describe(sourceKey: sourceKey, statusCode: 403),
          _describe(
            sourceKey: sourceKey,
            rawMessage: OnlineSourceErrorHints.nhentaiAgeGate,
            statusCode: 200,
          ),
        ]) {
          expect(
            error.actions.contains(OnlineSourceErrorAction.openWebDiagnostics),
            isFalse,
            reason: '$sourceKey 不应出现网页排查行动',
          );
        }
      }
    });
  });

  group('诊断 URL 能力表（P0 nhentai + P1-4 pixiv/ehentai）', () {
    test('详情 + 作品类错误 → 作品网页', () {
      for (final kind in [
        OnlineSourceErrorKind.notFound,
        OnlineSourceErrorKind.accessDenied,
        OnlineSourceErrorKind.pageMismatch,
      ]) {
        expect(
          onlineSourceDiagnosticUrl(
            sourceKey: 'nhentai',
            context: OnlineSourceErrorContext.detail,
            kind: kind,
            itemId: '12345',
          ),
          'https://nhentai.net/g/12345/',
        );
      }
    });

    test('详情 + 没有作品 ID → null', () {
      expect(
        onlineSourceDiagnosticUrl(
          sourceKey: 'nhentai',
          context: OnlineSourceErrorContext.detail,
          kind: OnlineSourceErrorKind.notFound,
        ),
        isNull,
      );
    });

    test('详情 + 网络类错误 → null', () {
      expect(
        onlineSourceDiagnosticUrl(
          sourceKey: 'nhentai',
          context: OnlineSourceErrorContext.detail,
          kind: OnlineSourceErrorKind.network,
          itemId: '12345',
        ),
        isNull,
      );
    });

    test('列表/接口 + 接口类错误 → API 文档', () {
      for (final kind in [
        OnlineSourceErrorKind.endpointInvalid,
        OnlineSourceErrorKind.endpointUpgraded,
        OnlineSourceErrorKind.pageMismatch,
      ]) {
        expect(
          onlineSourceDiagnosticUrl(
            sourceKey: 'nhentai',
            context: OnlineSourceErrorContext.list,
            kind: kind,
          ),
          'https://nhentai.net/api/v2/docs',
        );
        expect(
          onlineSourceDiagnosticUrl(
            sourceKey: 'nhentai',
            context: OnlineSourceErrorContext.api,
            kind: kind,
          ),
          'https://nhentai.net/api/v2/docs',
        );
      }
    });

    test('列表/接口 + 其他错误 → 站点首页', () {
      expect(
        onlineSourceDiagnosticUrl(
          sourceKey: 'nhentai',
          context: OnlineSourceErrorContext.list,
          kind: OnlineSourceErrorKind.rateLimited,
        ),
        'https://nhentai.net/',
      );
    });

    test('未登记诊断能力的源一律 null，且 hasOnlineSourceDiagnostics 为 false', () {
      for (final sourceKey
          in _sixSources.where((key) => !_diagnosticSources.contains(key))) {
        expect(
          onlineSourceDiagnosticUrl(
            sourceKey: sourceKey,
            context: OnlineSourceErrorContext.detail,
            kind: OnlineSourceErrorKind.notFound,
            itemId: '1',
          ),
          isNull,
        );
        expect(hasOnlineSourceDiagnostics(sourceKey), isFalse);
      }
      for (final sourceKey in _diagnosticSources) {
        expect(hasOnlineSourceDiagnostics(sourceKey), isTrue);
      }
      expect(hasOnlineSourceDiagnostics('unknown_source'), isFalse);
    });

    test('pixiv 详情/阅读 + 作品类错误 → artworks 作品网页', () {
      for (final kind in [
        OnlineSourceErrorKind.notFound,
        OnlineSourceErrorKind.accessDenied,
        OnlineSourceErrorKind.pageMismatch,
      ]) {
        for (final context in [
          OnlineSourceErrorContext.detail,
          OnlineSourceErrorContext.reader,
        ]) {
          expect(
            onlineSourceDiagnosticUrl(
              sourceKey: 'pixiv',
              context: context,
              kind: kind,
              itemId: '98765',
            ),
            'https://www.pixiv.net/artworks/98765',
          );
        }
      }
    });

    test('pixiv 详情缺 id / 网络类错误 → null；列表/接口 → 站点首页', () {
      expect(
        onlineSourceDiagnosticUrl(
          sourceKey: 'pixiv',
          context: OnlineSourceErrorContext.detail,
          kind: OnlineSourceErrorKind.notFound,
        ),
        isNull,
      );
      expect(
        onlineSourceDiagnosticUrl(
          sourceKey: 'pixiv',
          context: OnlineSourceErrorContext.detail,
          kind: OnlineSourceErrorKind.network,
          itemId: '98765',
        ),
        isNull,
      );
      expect(
        onlineSourceDiagnosticUrl(
          sourceKey: 'pixiv',
          context: OnlineSourceErrorContext.list,
          kind: OnlineSourceErrorKind.rateLimited,
        ),
        'https://www.pixiv.net/',
      );
    });

    test('ehentai 详情复用完整画廊链接（含 token），裸 gid 不拼不稳定 URL', () {
      const link = 'https://e-hentai.org/g/123456/abcdef1234/';
      for (final kind in [
        OnlineSourceErrorKind.notFound,
        OnlineSourceErrorKind.accessDenied,
        OnlineSourceErrorKind.pageMismatch,
      ]) {
        expect(
          onlineSourceDiagnosticUrl(
            sourceKey: 'ehentai',
            context: OnlineSourceErrorContext.detail,
            kind: kind,
            itemId: link,
          ),
          link,
        );
      }
      expect(
        onlineSourceDiagnosticUrl(
          sourceKey: 'ehentai',
          context: OnlineSourceErrorContext.detail,
          kind: OnlineSourceErrorKind.notFound,
          itemId: '123456',
        ),
        isNull,
        reason: '裸 gid 没有 token，不能保证打开的是该作品',
      );
      expect(
        onlineSourceDiagnosticUrl(
          sourceKey: 'ehentai',
          context: OnlineSourceErrorContext.detail,
          kind: OnlineSourceErrorKind.notFound,
          itemId: 'https://example.com/g/123456/abcdef/',
        ),
        isNull,
      );
      expect(
        onlineSourceDiagnosticUrl(
          sourceKey: 'ehentai',
          context: OnlineSourceErrorContext.list,
          kind: OnlineSourceErrorKind.rateLimited,
        ),
        'https://e-hentai.org/',
      );
    });

    test('pixiv 404 详情映射后带网页排查行动，未登记源仍没有', () {
      final pixiv = _describe(sourceKey: 'pixiv', statusCode: 404);
      expect(
          pixiv.actions, contains(OnlineSourceErrorAction.openWebDiagnostics));
      expect(pixiv.detail, contains('https://www.pixiv.net/artworks/12345'));
      final jm = _describe(sourceKey: 'jm', statusCode: 404);
      expect(
        jm.actions.contains(OnlineSourceErrorAction.openWebDiagnostics),
        isFalse,
      );
    });
  });

  group('ExploreErrorCode → 映射（7 值全覆盖，状态码优先）', () {
    test('loginRequired → loginRequired', () {
      expect(
        _fromExplore(ExploreErrorCode.loginRequired).kind,
        OnlineSourceErrorKind.loginRequired,
      );
    });

    test('accessDenied → accessDenied', () {
      expect(
        _fromExplore(ExploreErrorCode.accessDenied).kind,
        OnlineSourceErrorKind.accessDenied,
      );
    });

    test('network → network，标题为中文网络提示', () {
      final error = _fromExplore(ExploreErrorCode.network);
      expect(error.kind, OnlineSourceErrorKind.network);
      expect(error.title, '网络连接失败');
      // §7.1 #8 + G4 复审裁定：list network 应能打开站点首页做诊断。
      expect(
        error.actions,
        contains(OnlineSourceErrorAction.openWebDiagnostics),
      );
      expect(error.diagnosticUrl, isNotNull);
    });

    test('G4 裁定：list network 有网页排查、detail network 没有', () {
      final list = _fromExplore(ExploreErrorCode.network);
      final detail = _describe(
        errorCode: ResErrorCode.network,
        rawMessage: 'The connection errored',
        itemId: null,
      );
      expect(
        list.actions,
        contains(OnlineSourceErrorAction.openWebDiagnostics),
      );
      expect(
        detail.actions.contains(OnlineSourceErrorAction.openWebDiagnostics),
        isFalse,
      );
    });

    test('parse → pageMismatch/none', () {
      final error = _fromExplore(ExploreErrorCode.parse);
      expect(error.kind, OnlineSourceErrorKind.pageMismatch);
      expect(error.variant, OnlineSourceErrorVariant.none);
    });

    test('invalidArgument → badRequest', () {
      expect(
        _fromExplore(ExploreErrorCode.invalidArgument).kind,
        OnlineSourceErrorKind.badRequest,
      );
    });

    test('unsupported → endpointInvalid', () {
      expect(
        _fromExplore(ExploreErrorCode.unsupported).kind,
        OnlineSourceErrorKind.endpointInvalid,
      );
    });

    test('expiredContinuation → continuationExpired，不得落到 pageMismatch/unknown',
        () {
      final error = _fromExplore(ExploreErrorCode.expiredContinuation);
      expect(error.kind, OnlineSourceErrorKind.continuationExpired);
      expect(error.kind, isNot(OnlineSourceErrorKind.pageMismatch));
      expect(error.kind, isNot(OnlineSourceErrorKind.unknown));
      expect(error.title, '续页已过期');
      expect(error.message, contains('从头'));
      expect(error.actions, {OnlineSourceErrorAction.retry});
    });

    test('7 个 ExploreErrorCode 全部有确定映射（无遗漏）', () {
      final expected = <ExploreErrorCode, OnlineSourceErrorKind>{
        ExploreErrorCode.loginRequired: OnlineSourceErrorKind.loginRequired,
        ExploreErrorCode.accessDenied: OnlineSourceErrorKind.accessDenied,
        ExploreErrorCode.network: OnlineSourceErrorKind.network,
        ExploreErrorCode.parse: OnlineSourceErrorKind.pageMismatch,
        ExploreErrorCode.invalidArgument: OnlineSourceErrorKind.badRequest,
        ExploreErrorCode.unsupported: OnlineSourceErrorKind.endpointInvalid,
        ExploreErrorCode.expiredContinuation:
            OnlineSourceErrorKind.continuationExpired,
      };
      expect(expected.length, ExploreErrorCode.values.length);
      for (final entry in expected.entries) {
        expect(
          _fromExplore(entry.key).kind,
          entry.value,
          reason: '${entry.key} 的映射不符合 §4.1 表',
        );
      }
    });

    test('状态码优先于 ExploreErrorCode（404/429/401/500）', () {
      // explore_error_from_res 对 404/429 会先给 network 码，映射必须看状态码。
      expect(
        _fromExplore(ExploreErrorCode.network, statusCode: 404).kind,
        OnlineSourceErrorKind.endpointInvalid,
      );
      expect(
        _fromExplore(ExploreErrorCode.network, statusCode: 429).kind,
        OnlineSourceErrorKind.rateLimited,
      );
      expect(
        _fromExplore(ExploreErrorCode.network, statusCode: 401).kind,
        OnlineSourceErrorKind.loginRequired,
      );
      expect(
        _fromExplore(ExploreErrorCode.network, statusCode: 500).kind,
        OnlineSourceErrorKind.network,
      );
      expect(
        _fromExplore(ExploreErrorCode.parse, statusCode: 500).kind,
        OnlineSourceErrorKind.network,
      );
    });

    test('探索 404 一律 endpointInvalid（不会出现 notFound）', () {
      expect(
        _fromExplore(ExploreErrorCode.network, statusCode: 404).kind,
        isNot(OnlineSourceErrorKind.notFound),
      );
    });

    test('探索层同样识别网络层 hint', () {
      final error = onlineSourceErrorFromExplore(
        sourceKey: 'nhentai',
        error: const ExploreError(
          ExploreErrorCode.parse,
          OnlineSourceErrorHints.nhentaiAgeGate,
          statusCode: 200,
        ),
        context: OnlineSourceErrorContext.list,
      );
      expect(error.kind, OnlineSourceErrorKind.pageMismatch);
      expect(error.variant, OnlineSourceErrorVariant.ageGate);
    });
  });

  group('P0-9 源无关矩阵：六个 sourceKey 都出中文提示', () {
    for (final sourceKey in _sixSources) {
      group(sourceKey, () {
        test('401 → 中文「需要登录」+ 行动', () {
          final error = _describe(sourceKey: sourceKey, statusCode: 401);
          expect(error.title, '需要登录');
          expect(error.message, contains('登录'));
          expect(
            error.actions,
            containsAll({
              OnlineSourceErrorAction.login,
              OnlineSourceErrorAction.retry,
              OnlineSourceErrorAction.copyDiagnostics,
            }),
          );
          expect(error.message.contains('Invalid Status Code'), isFalse);
        });

        test('403 → 中文「访问被拒绝」+ 行动', () {
          final error = _describe(sourceKey: sourceKey, statusCode: 403);
          expect(error.title, '访问被拒绝');
          expect(error.actions, contains(OnlineSourceErrorAction.retry));
        });

        test('parse（无 hint）→ 中文「页面结构无法识别」', () {
          final error = _describe(
            sourceKey: sourceKey,
            errorCode: ResErrorCode.parse,
            rawMessage: _englishStack,
          );
          expect(error.title, '页面结构无法识别');
          expect(error.message.contains('Null check operator'), isFalse);
        });

        test('network → 中文「网络连接失败」', () {
          final error = _describe(
            sourceKey: sourceKey,
            errorCode: ResErrorCode.network,
            rawMessage: 'The connection errored: Connection reset by peer',
          );
          expect(error.title, '网络连接失败');
          expect(error.message.contains('Connection reset'), isFalse);
        });

        test('未登记诊断能力的源不出现网页排查', () {
          final expectWeb = _diagnosticSources.contains(sourceKey);
          // ehentai 详情页的 id 是完整画廊链接（含 token）；裸 gid 不登记诊断
          // URL，所以这里必须用真实形态的 itemId 才能断言「登记源有网页排查」。
          final itemId = sourceKey == 'ehentai'
              ? 'https://e-hentai.org/g/1/abcdef/'
              : '12345';
          for (final error in [
            _describe(sourceKey: sourceKey, statusCode: 403, itemId: itemId),
            _describe(sourceKey: sourceKey, statusCode: 404, itemId: itemId),
            _describe(
              sourceKey: sourceKey,
              rawMessage: OnlineSourceErrorHints.nhentaiAgeGate,
              statusCode: 200,
              itemId: itemId,
            ),
          ]) {
            expect(
              error.actions
                  .contains(OnlineSourceErrorAction.openWebDiagnostics),
              expectWeb,
              reason: sourceKey,
            );
          }
          expect(hasOnlineSourceDiagnostics(sourceKey), expectWeb);
        });

        test('loadData 抛异常的英文栈不进主文案（中文兜底）', () async {
          final logic = OnlineComicPageLogic<int>(
            loadData: () async => throw StateError(_englishStack),
          );
          addTearDown(logic.dispose);
          logic.startLoadingIfNeeded();
          await pumpEventQueue();
          final raw = logic.error ?? '';
          expect(raw, isNotEmpty);
          final error = describeOnlineSourceError(
            sourceKey: sourceKey,
            context: OnlineSourceErrorContext.detail,
            rawMessage: raw,
            errorCode: logic.errorCode,
            statusCode: logic.statusCode,
            itemId: '1',
          );
          // §4.1 第 11 条：错误码与状态码皆空 → network，因此标题是「网络连接失败」。
          // G4 裁定（见计划 64 §11 e3-exec G4 修复）：异常/无码无状态一律 network；
          // unknown 只用于「有状态码但未被覆盖」的情况（上方 418 用例）。
          expect(error.kind, OnlineSourceErrorKind.network);
          expect(error.title, '网络连接失败');
          expect(error.message.contains('Null check operator'), isFalse);
          expect(error.detail, contains('Null check operator'));
        });
      });
    }
  });

  group('OnlineComicLoadException（P1-1 阅读页抓图失败）', () {
    test('携带 message/errorCode/statusCode，toString 保留原始信息', () {
      const exception = OnlineComicLoadException(
        message: 'Login expired',
        errorCode: ResErrorCode.loginRequired,
        statusCode: 401,
      );
      expect(exception.message, 'Login expired');
      expect(exception.errorCode, ResErrorCode.loginRequired);
      expect(exception.statusCode, 401);
      expect(exception.toString(), 'Login expired');
    });

    test('NH 阅读页 401 → 中文「需要登录」，英文原文只进诊断详情', () {
      const exception = OnlineComicLoadException(
        message: 'Login expired: Invalid Status Code: 401.',
        errorCode: ResErrorCode.loginRequired,
        statusCode: 401,
      );
      final error = describeOnlineSourceError(
        sourceKey: 'nhentai',
        context: OnlineSourceErrorContext.reader,
        rawMessage: exception.message,
        errorCode: exception.errorCode,
        statusCode: exception.statusCode,
        itemId: '12345',
      );
      expect(error.title, '需要登录');
      expect(error.message.contains('Login expired'), isFalse);
      expect(error.message.contains('Invalid Status Code'), isFalse);
      expect(error.detail, contains('Login expired'));
    });

    test('NH 阅读页 200 年龄门 hint → 「需要年龄确认」，不给结构错误', () {
      const exception = OnlineComicLoadException(
        message: OnlineSourceErrorHints.nhentaiAgeGate,
        errorCode: ResErrorCode.parse,
        statusCode: 200,
      );
      final error = describeOnlineSourceError(
        sourceKey: 'nhentai',
        context: OnlineSourceErrorContext.reader,
        rawMessage: exception.message,
        errorCode: exception.errorCode,
        statusCode: exception.statusCode,
        itemId: '12345',
      );
      expect(error.kind, OnlineSourceErrorKind.pageMismatch);
      expect(error.variant, OnlineSourceErrorVariant.ageGate);
      expect(error.title, '需要年龄确认');
      expect(error.message.contains('age_verified'), isFalse);
    });
  });

  group('OnlineComicPageLogic 错误态（P0-2）', () {
    test('loadData 抛异常 → loading 置 false 且 error 非空', () async {
      final logic = OnlineComicPageLogic<int>(
        loadData: () async => throw StateError('boom'),
      );
      addTearDown(logic.dispose);
      expect(logic.loading, isTrue);
      logic.startLoadingIfNeeded();
      await pumpEventQueue();
      expect(logic.loading, isFalse);
      expect(logic.error, isNotNull);
      expect(logic.error, contains('boom'));
      expect(logic.errorCode, isNull);
      expect(logic.statusCode, isNull);
      expect(logic.data, isNull);
    });

    test('Res.error → errorCode/statusCode 保留', () async {
      final logic = OnlineComicPageLogic<int>(
        loadData: () async => const Res.error(
          '需要登录',
          errorCode: ResErrorCode.loginRequired,
          statusCode: 401,
        ),
      );
      addTearDown(logic.dispose);
      logic.startLoadingIfNeeded();
      await pumpEventQueue();
      expect(logic.loading, isFalse);
      expect(logic.error, '需要登录');
      expect(logic.errorCode, ResErrorCode.loginRequired);
      expect(logic.statusCode, 401);
    });

    test('成功加载 → data 写入且 loading 置 false', () async {
      final logic =
          OnlineComicPageLogic<int>(loadData: () async => const Res(7));
      addTearDown(logic.dispose);
      logic.startLoadingIfNeeded();
      await pumpEventQueue();
      expect(logic.loading, isFalse);
      expect(logic.error, isNull);
      expect(logic.data, 7);
      expect(logic.errorCode, isNull);
      expect(logic.statusCode, isNull);
    });

    test('失败后 retry 可以恢复成功', () async {
      var calls = 0;
      final logic = OnlineComicPageLogic<int>(
        loadData: () async {
          calls++;
          if (calls == 1) throw StateError('first failed');
          return const Res(11);
        },
      );
      addTearDown(logic.dispose);
      logic.startLoadingIfNeeded();
      await pumpEventQueue();
      expect(logic.error, isNotNull);
      logic.retry();
      expect(logic.loading, isTrue);
      expect(logic.error, isNull);
      await pumpEventQueue();
      expect(logic.loading, isFalse);
      expect(logic.error, isNull);
      expect(logic.data, 11);
    });

    test('旧请求失败不覆盖新请求状态（generation 检查）', () async {
      final first = Completer<Res<int>>();
      final second = Completer<Res<int>>();
      var calls = 0;
      final logic = OnlineComicPageLogic<int>(
        loadData: () {
          calls++;
          return calls == 1 ? first.future : second.future;
        },
      );
      addTearDown(logic.dispose);
      logic.startLoadingIfNeeded();
      await pumpEventQueue();
      logic.retry();
      second.complete(const Res(3));
      await pumpEventQueue();
      expect(logic.data, 3);
      expect(logic.loading, isFalse);
      first.complete(const Res.error('旧请求失败'));
      await pumpEventQueue();
      expect(logic.error, isNull);
      expect(logic.data, 3);
      expect(logic.loading, isFalse);
    });
  });
}
