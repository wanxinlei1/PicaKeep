/// `OnlineComicErrorView` 的 widget 契约测试（计划 64 · P0-3）。
///
/// 锁住用户可见行为：
/// - 每个错误类型显示中文标题/正文，原始英文只藏在默认折叠的诊断详情里；
/// - 按钮组合由映射层的行动集合与回调能力共同决定；
/// - 「双通道说明」只在可网页排查时出现（否则会误导用户以为网页能打开
///   就代表接口可用）；
/// - 320dp 窄屏 / 1.8 倍字号下不溢出。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error_hints.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_components.dart';

const _englishStack = 'Null check operator used on a null value';

OnlineSourceError _errorFor({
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

/// 统一挂载入口：所有测试用真实 Material 主题渲染生产组件。
Future<void> _pumpView(
  WidgetTester tester,
  OnlineSourceError error, {
  VoidCallback? onRetry,
  VoidCallback? onLogin,
  VoidCallback? onOpenWeb,
  VoidCallback? onCopyDiagnostics,
  Size size = const Size(390, 844),
  double textScale = 1.0,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: MediaQuery(
        data: MediaQueryData(
          size: size,
          textScaler: TextScaler.linear(textScale),
        ),
        child: Scaffold(
          body: OnlineComicErrorView(
            error: error,
            onRetry: onRetry ?? () {},
            onLogin: onLogin,
            onOpenWeb: onOpenWeb,
            onCopyDiagnostics: onCopyDiagnostics,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _button(String key) => find.byKey(ValueKey(key));

/// 断言视图里**恰好**出现 [expected] 声明的行动按钮（其余按钮不得出现）。
void _expectButtons(Set<String> expected) {
  const keys = <String, String>{
    'retry': 'online-comic-error-retry',
    'login': 'online-comic-error-login',
    'open-web': 'online-comic-error-open-web',
    'copy-diagnostics': 'online-comic-error-copy-diagnostics',
  };
  for (final entry in keys.entries) {
    expect(
      _button(entry.value),
      expected.contains(entry.key) ? findsOneWidget : findsNothing,
      reason: entry.key,
    );
  }
}

void main() {
  group('中文标题/正文', () {
    testWidgets('notFound 渲染中文标题与正文', (tester) async {
      await _pumpView(tester, _errorFor(statusCode: 404));
      expect(find.text('作品不存在'), findsOneWidget);
      expect(find.textContaining('404'), findsOneWidget);
      expect(find.textContaining('删除'), findsOneWidget);
    });

    testWidgets('network 主文案不出现英文异常栈', (tester) async {
      await _pumpView(
        tester,
        _errorFor(
          rawMessage: 'The connection errored: Connection reset by peer',
          errorCode: ResErrorCode.network,
        ),
      );
      expect(find.text('网络连接失败'), findsOneWidget);
      expect(find.textContaining('Connection reset'), findsNothing);
      expect(find.textContaining('The connection errored'), findsNothing);
    });
  });

  group('按钮组合', () {
    testWidgets('rateLimited → 重试 + 复制诊断，无网页排查/去登录', (tester) async {
      await _pumpView(
        tester,
        _errorFor(statusCode: 429),
        onLogin: () {},
        onOpenWeb: () {},
        onCopyDiagnostics: () {},
      );
      expect(_button('online-comic-error-retry'), findsOneWidget);
      expect(_button('online-comic-error-copy-diagnostics'), findsOneWidget);
      expect(_button('online-comic-error-open-web'), findsNothing);
      expect(_button('online-comic-error-login'), findsNothing);
    });

    testWidgets('loginRequired → 去登录 + 重试 + 复制诊断，无网页排查',
        (tester) async {
      await _pumpView(
        tester,
        _errorFor(statusCode: 401),
        onLogin: () {},
        onOpenWeb: () {},
        onCopyDiagnostics: () {},
      );
      expect(_button('online-comic-error-login'), findsOneWidget);
      expect(_button('online-comic-error-retry'), findsOneWidget);
      expect(_button('online-comic-error-copy-diagnostics'), findsOneWidget);
      expect(_button('online-comic-error-open-web'), findsNothing);
    });

    testWidgets('notFound(nhentai) → 重试 + 网页排查 + 复制诊断，无去登录',
        (tester) async {
      await _pumpView(
        tester,
        _errorFor(statusCode: 404),
        onLogin: () {},
        onOpenWeb: () {},
        onCopyDiagnostics: () {},
      );
      expect(_button('online-comic-error-retry'), findsOneWidget);
      expect(_button('online-comic-error-open-web'), findsOneWidget);
      expect(_button('online-comic-error-copy-diagnostics'), findsOneWidget);
      expect(_button('online-comic-error-login'), findsNothing);
    });

    testWidgets('endpointUpgraded → 网页排查 + 复制诊断，无重试', (tester) async {
      await _pumpView(
        tester,
        _errorFor(
          context: OnlineSourceErrorContext.list,
          rawMessage: OnlineSourceErrorHints.nhentaiLegacyEndpoint,
          statusCode: 403,
        ),
        onOpenWeb: () {},
        onCopyDiagnostics: () {},
      );
      expect(_button('online-comic-error-open-web'), findsOneWidget);
      expect(_button('online-comic-error-copy-diagnostics'), findsOneWidget);
      expect(_button('online-comic-error-retry'), findsNothing);
    });

    testWidgets('ageGate → 重试 + 网页排查 + 去登录 + 复制诊断', (tester) async {
      await _pumpView(
        tester,
        _errorFor(
          rawMessage: OnlineSourceErrorHints.nhentaiAgeGate,
          statusCode: 200,
        ),
        onLogin: () {},
        onOpenWeb: () {},
        onCopyDiagnostics: () {},
      );
      expect(_button('online-comic-error-retry'), findsOneWidget);
      expect(_button('online-comic-error-open-web'), findsOneWidget);
      expect(_button('online-comic-error-login'), findsOneWidget);
      expect(_button('online-comic-error-copy-diagnostics'), findsOneWidget);
    });

    testWidgets('回调为空时不渲染对应按钮（能力过滤）', (tester) async {
      await _pumpView(tester, _errorFor(statusCode: 404));
      // 只给了 onRetry：网页排查/复制诊断/去登录都不渲染。
      expect(_button('online-comic-error-retry'), findsOneWidget);
      expect(_button('online-comic-error-open-web'), findsNothing);
      expect(_button('online-comic-error-copy-diagnostics'), findsNothing);
      expect(_button('online-comic-error-login'), findsNothing);
    });
  });

  group('按钮组合（G4 补全：每个 kind 对照文案表）', () {
    final cases =
        <({String label, OnlineSourceError error, Set<String> buttons})>[
      (
        label: 'accessDenied(403)',
        error: _errorFor(statusCode: 403),
        buttons: {'retry', 'open-web', 'copy-diagnostics'},
      ),
      (
        label: 'badRequest(400)',
        error: _errorFor(statusCode: 400),
        buttons: {'retry', 'copy-diagnostics'},
      ),
      (
        label: 'network（英文栈不进主文案）',
        error: _errorFor(
          rawMessage: 'The connection errored: Connection reset by peer',
          errorCode: ResErrorCode.network,
        ),
        buttons: {'retry', 'copy-diagnostics'},
      ),
      (
        label: 'unknown(418，原始串只进诊断详情)',
        error: _errorFor(statusCode: 418, rawMessage: _englishStack),
        buttons: {'retry', 'copy-diagnostics'},
      ),
      (
        label: 'pageMismatch/none(parse)',
        error: _errorFor(
          rawMessage: 'Failed to Parse Data: $_englishStack',
          errorCode: ResErrorCode.parse,
        ),
        buttons: {'retry', 'open-web', 'copy-diagnostics'},
      ),
      (
        label: 'continuationExpired（仅重试）',
        error: onlineSourceErrorFromExplore(
          sourceKey: 'nhentai',
          context: OnlineSourceErrorContext.list,
          error: const ExploreError(
            ExploreErrorCode.expiredContinuation,
            '续页句柄已过期',
          ),
        ),
        buttons: {'retry'},
      ),
    ];

    for (final c in cases) {
      testWidgets('${c.label} → 标题「${c.error.title}」+ 行动集合', (tester) async {
        await _pumpView(
          tester,
          c.error,
          onLogin: () {},
          onOpenWeb: () {},
          onCopyDiagnostics: () {},
        );
        expect(find.text(c.error.title), findsOneWidget);
        expect(find.text(c.error.message), findsOneWidget);
        // 主文案区不得出现原始英文栈（它们只允许在折叠的「诊断详情」里）。
        expect(find.textContaining('Null check operator'), findsNothing);
        expect(find.textContaining('Connection reset'), findsNothing);
        expect(find.textContaining('Failed to Parse Data'), findsNothing);
        _expectButtons(c.buttons);
        expect(tester.takeException(), isNull);
      });
    }
  });

  group('双通道说明', () {
    testWidgets('可网页排查的源显示说明', (tester) async {
      await _pumpView(
        tester,
        _errorFor(statusCode: 404),
        onOpenWeb: () {},
      );
      expect(find.text(OnlineComicErrorView.channelNote), findsOneWidget);
    });

    testWidgets('未登记诊断能力的源不显示说明', (tester) async {
      await _pumpView(
        tester,
        _errorFor(sourceKey: 'jm', statusCode: 404),
        onOpenWeb: () {},
      );
      expect(find.text(OnlineComicErrorView.channelNote), findsNothing);
    });

    testWidgets('network 类型（无网页排查）不显示说明', (tester) async {
      await _pumpView(
        tester,
        _errorFor(errorCode: ResErrorCode.network),
        onOpenWeb: () {},
      );
      expect(find.text(OnlineComicErrorView.channelNote), findsNothing);
    });
  });

  group('诊断详情', () {
    testWidgets('默认折叠，原始英文不可见；展开后可见', (tester) async {
      final error = _errorFor(
        rawMessage: 'Failed to Parse Data: $_englishStack',
        errorCode: ResErrorCode.parse,
      );
      await _pumpView(tester, error);
      expect(find.text('诊断详情'), findsOneWidget);
      expect(find.textContaining('Null check operator'), findsNothing);
      await tester.tap(find.text('诊断详情'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Null check operator'), findsOneWidget);
    });
  });

  group('按钮回调', () {
    testWidgets('点击各按钮触发对应回调', (tester) async {
      var retried = 0;
      var loggedIn = 0;
      var openedWeb = 0;
      var copied = 0;
      await _pumpView(
        tester,
        _errorFor(
          rawMessage: OnlineSourceErrorHints.nhentaiAgeGate,
          statusCode: 200,
        ),
        onRetry: () => retried++,
        onLogin: () => loggedIn++,
        onOpenWeb: () => openedWeb++,
        onCopyDiagnostics: () => copied++,
      );
      await tester.tap(_button('online-comic-error-retry'));
      await tester.tap(_button('online-comic-error-login'));
      await tester.tap(_button('online-comic-error-open-web'));
      await tester.tap(_button('online-comic-error-copy-diagnostics'));
      await tester.pumpAndSettle();
      expect(retried, 1);
      expect(loggedIn, 1);
      expect(openedWeb, 1);
      expect(copied, 1);
    });
  });

  group('窄屏布局', () {
    testWidgets('320dp 宽度不溢出', (tester) async {
      await _pumpView(
        tester,
        _errorFor(
          rawMessage: OnlineSourceErrorHints.nhentaiAgeGate,
          statusCode: 200,
        ),
        onLogin: () {},
        onOpenWeb: () {},
        onCopyDiagnostics: () {},
        size: const Size(320, 640),
      );
      expect(tester.takeException(), isNull);
      expect(_button('online-comic-error-retry'), findsOneWidget);
    });

    testWidgets('320dp 宽度 + 1.8 倍字号不溢出', (tester) async {
      await _pumpView(
        tester,
        _errorFor(
          rawMessage: OnlineSourceErrorHints.nhentaiAgeGate,
          statusCode: 200,
        ),
        onLogin: () {},
        onOpenWeb: () {},
        onCopyDiagnostics: () {},
        size: const Size(320, 640),
        textScale: 1.8,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
