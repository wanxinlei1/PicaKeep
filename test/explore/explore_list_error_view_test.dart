/// 探索列表失败错误视图（[exploreListErrorView]）的宿主测试（计划 64 §P0-6）。
///
/// 复用 `test/explore/explore_list_controller_test.dart` 的 scripted provider 模式：
/// 真实的 [ExploreListController] + fake provider 返回 [ExploreFailure]，让
/// `controller.load` 真的失败，再拿 `state.error` 驱动生产 helper 渲染。
///
/// 覆盖：
/// - NH 列表网络失败 → 中文标题/正文（原文英文栈不出现）+「重试」+「网页排查」
///   （§7.1 #8 口径：list network 可打开站点首页/API 文档做诊断）；
/// - `expiredContinuation` → 「续页已过期」、可点「重试」，不渲染结构错误文案，
///   也不出现「网页排查」；
/// - pageMismatch（行动集合含 openWebDiagnostics）→ 仍出现「网页排查」；
/// - 未登记诊断能力的源 → 原样文案、不出现「网页排查」（防回归契约）；
/// - `exploreErrorHasWebDiagnostics` 的三入口统一判断直接单测锁住（防漂移）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/pages/explore/explore_common.dart';
import 'package:picakeep/pages/explore/explore_list_controller.dart';

/// 只服务 `loadComics` 的可编程 provider；可指定下一次返回的失败。
class _FailingProvider implements ExploreProvider {
  _FailingProvider(this.descriptor);

  @override
  final ExploreSourceDescriptor descriptor;

  ExploreError? failure;
  int loadCalls = 0;

  @override
  bool get isLoggedIn => true;

  @override
  String get contextFingerprint => 'fp-list-error';

  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
          ExploreRequest request) =>
      throw UnimplementedError('本文件不覆盖目录加载');

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(
          ExploreRequest request) =>
      throw UnimplementedError('本文件不覆盖概览加载');

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(
      ExploreRequest request) async {
    loadCalls++;
    final error = failure;
    if (error != null) return ExploreFailure<ExploreComicPage>(error);
    return ExploreSuccess<ExploreComicPage>(ExploreComicPage(
      sourceKey: descriptor.sourceKey,
      entryId: request.entryId,
      items: const <BaseComic>[],
    ));
  }
}

const ExploreSourceDescriptor _nhentaiDescriptor = ExploreSourceDescriptor(
  sourceKey: 'nhentai',
  name: 'nhentai',
  requiresLogin: false,
  entries: <ExploreEntry>[
    ExploreEntry(
      id: 'list',
      label: '列表',
      kind: ExploreSectionKind.recommend,
    ),
  ],
);

const ExploreSourceDescriptor _jmDescriptor = ExploreSourceDescriptor(
  sourceKey: 'jm',
  name: '禁漫',
  requiresLogin: false,
  entries: <ExploreEntry>[
    ExploreEntry(
      id: 'list',
      label: '列表',
      kind: ExploreSectionKind.recommend,
    ),
  ],
);

/// 真实控制器走一次失败的 `load`，返回交给生产视图的 `ExploreError`。
Future<ExploreError> _loadFailure(
  ExploreSourceDescriptor descriptor,
  ExploreError failure,
) async {
  final provider = _FailingProvider(descriptor)..failure = failure;
  final registry = ExploreRegistry()..register(provider);
  final controller = ExploreListController(
    registry: registry,
    sourceKey: descriptor.sourceKey,
    entryId: 'list',
    sessionId: registry.createSession(),
  );
  await controller.load();
  final error = controller.state.error;
  controller.dispose();
  expect(error, isNotNull, reason: '宿主前提：controller 必须真的进入失败态');
  return error!;
}

Future<void> _pumpView(
  WidgetTester tester,
  Widget view,
) async {
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: view)));
}

void main() {
  group('exploreErrorHasWebDiagnostics（结果列表/分区/页脚统一判断）', () {
    OnlineSourceError mapped(ExploreErrorCode code) =>
        onlineSourceErrorFromExplore(
          sourceKey: 'nhentai',
          context: OnlineSourceErrorContext.list,
          error: ExploreError(code, 'x'),
        );

    test('network（§7.1 #8 口径）→ 有网页排查', () {
      final error = mapped(ExploreErrorCode.network);
      expect(
        error.actions,
        contains(OnlineSourceErrorAction.openWebDiagnostics),
      );
      expect(error.diagnosticUrl, isNotNull);
      expect(exploreErrorHasWebDiagnostics(error), isTrue);
    });

    test('continuationExpired / rateLimited → 无网页排查', () {
      expect(
        exploreErrorHasWebDiagnostics(
            mapped(ExploreErrorCode.expiredContinuation)),
        isFalse,
      );
      final rateLimited = onlineSourceErrorFromExplore(
        sourceKey: 'nhentai',
        context: OnlineSourceErrorContext.list,
        error: const ExploreError(
          ExploreErrorCode.network,
          '限流',
          statusCode: 429,
        ),
      );
      expect(
        rateLimited.actions
            .contains(OnlineSourceErrorAction.openWebDiagnostics),
        isFalse,
      );
      expect(exploreErrorHasWebDiagnostics(rateLimited), isFalse);
    });

    test('pageMismatch（能力表登记）→ 有网页排查', () {
      expect(
        exploreErrorHasWebDiagnostics(mapped(ExploreErrorCode.parse)),
        isTrue,
      );
    });
  });

  testWidgets('NH 列表网络失败：中文标题/正文 + 重试 + 网页排查，英文栈不进主文案',
      (tester) async {
    final error = await _loadFailure(
      _nhentaiDescriptor,
      const ExploreError(
        ExploreErrorCode.network,
        'The connection errored: Connection reset by peer',
      ),
    );
    var retried = 0;
    await _pumpView(
      tester,
      exploreListErrorView(
        sourceKey: 'nhentai',
        error: error,
        onRetry: () async => retried++,
      ),
    );

    expect(find.text('网络连接失败'), findsOneWidget);
    expect(find.textContaining('请检查网络或代理后重试'), findsOneWidget);
    // 原始英文栈只允许在诊断详情/日志里，不得出现在列表错误主文案。
    expect(find.textContaining('The connection errored'), findsNothing);
    expect(find.textContaining('Connection reset'), findsNothing);
    expect(find.text('重试'), findsOneWidget);
    // §7.1 #8 口径（G4 复审裁定）：list network 给了 openWebDiagnostics 行动。
    expect(find.text('网页排查'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(retried, 1);
  });

  testWidgets('pageMismatch（行动集合含网页排查）→ 中文映射 + 网页排查仍出现',
      (tester) async {
    final error = await _loadFailure(
      _nhentaiDescriptor,
      const ExploreError(ExploreErrorCode.parse, 'Failed to parse response'),
    );
    await _pumpView(
      tester,
      exploreListErrorView(
        sourceKey: 'nhentai',
        error: error,
        onRetry: () async {},
      ),
    );

    expect(find.text('页面结构无法识别'), findsOneWidget);
    expect(find.text('网页排查'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.textContaining('Failed to parse'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('expiredContinuation：续页已过期，重试可点，不渲染结构错误文案',
      (tester) async {
    final error = await _loadFailure(
      _nhentaiDescriptor,
      const ExploreError(
        ExploreErrorCode.expiredContinuation,
        '续页句柄已过期',
      ),
    );
    var retried = 0;
    await _pumpView(
      tester,
      exploreListErrorView(
        sourceKey: 'nhentai',
        error: error,
        onRetry: () async => retried++,
      ),
    );

    expect(find.text('续页已过期'), findsOneWidget);
    expect(find.textContaining('重新从头加载列表即可'), findsOneWidget);
    expect(find.text('页面结构无法识别'), findsNothing);
    expect(find.textContaining('站点返回的内容无法解析'), findsNothing);
    expect(find.text('重试'), findsOneWidget);
    // continuationExpired 只有 retry 行动；能力表虽给列表首页 URL，也不渲染按钮。
    expect(find.text('网页排查'), findsNothing);

    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(retried, 1);
  });

  testWidgets('未登记诊断能力的源：原样文案、不出现网页排查（防回归）',
      (tester) async {
    final error = await _loadFailure(
      _jmDescriptor,
      const ExploreError(ExploreErrorCode.network, '网络请求失败'),
    );
    var retried = 0;
    await _pumpView(
      tester,
      exploreListErrorView(
        sourceKey: 'jm',
        error: error,
        onRetry: () async => retried++,
      ),
    );

    expect(find.text('网络请求失败'), findsOneWidget);
    expect(find.text('网页排查'), findsNothing);
    expect(find.text('重试'), findsOneWidget);
  });
}
