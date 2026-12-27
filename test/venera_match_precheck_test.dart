/// venera 匹配前预检（89 §14.16）的纯函数单测。
///
/// 预检不碰网络/库：源启用、NH 登录与过盾、错误归类都由可注入的
/// [VeneraMatchPrecheckProbe] 提供，这里逐项验证判定与文案。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/foundation/venera_match_precheck.dart';
import 'package:picakeep/foundation/venera_match_runner.dart'
    show VeneraMatchBatchScope;
import 'package:picakeep/foundation/venera_match_store.dart';

VeneraMatchEntry _entry({
  String entryId = 'e1',
  String name = '条目',
  VeneraMatchState state = VeneraMatchState.covered,
  String? baselineSourceKey = 'jm',
  VeneraMatchOutcome? errorKind,
  String? errorMessage,
}) {
  return VeneraMatchEntry(
    rootPath: 'C:/root',
    entryId: entryId,
    directoryName: name,
    baselineCovered: state == VeneraMatchState.covered,
    baselineSourceKey: baselineSourceKey,
    state: state,
    lastErrorKind: errorKind,
    lastErrorMessage: errorMessage,
    updatedAt: 0,
  );
}

VeneraMatchPrecheckProbe _probe({
  bool Function(String detailSourceKey)? sourceEnabled,
  String? Function(String baselineSourceKey)? resolveSource,
  VeneraMatchNhentaiStatus? Function()? nhentaiStatus,
  String Function(String sourceKey)? sourceDisplayName,
  bool Function(String searchSourceKey)? searchSourceUsable,
}) {
  return VeneraMatchPrecheckProbe(
    sourceEnabled: sourceEnabled ?? (_) => true,
    resolveSource: resolveSource ?? (key) => key,
    nhentaiStatus: nhentaiStatus ?? () => null,
    sourceDisplayName: sourceDisplayName ?? (key) => key,
    searchSourceUsable: searchSourceUsable ?? (_) => true,
  );
}

void main() {
  group('selectVeneraMatchPrecheckEntries（与 runner 的 _selectTargets 同口径）', () {
    final covered = _entry(entryId: 'c', state: VeneraMatchState.covered);
    final uncovered = _entry(
      entryId: 'u',
      state: VeneraMatchState.uncovered,
      baselineSourceKey: null,
    );
    final failed = _entry(
      entryId: 'f',
      state: VeneraMatchState.covered,
      errorKind: VeneraMatchOutcome.failed,
      errorMessage: '超时',
    );
    final writeFailed = _entry(
      entryId: 'w',
      state: VeneraMatchState.covered,
      errorKind: VeneraMatchOutcome.writeFailed,
    );
    final noMatch = _entry(
      entryId: 'n',
      state: VeneraMatchState.covered,
      errorKind: VeneraMatchOutcome.noMatch,
    );
    final matched = _entry(entryId: 'm', state: VeneraMatchState.matched);
    final ignored = _entry(entryId: 'i', state: VeneraMatchState.ignored);
    final all = <VeneraMatchEntry>[
      covered,
      uncovered,
      failed,
      writeFailed,
      noMatch,
      matched,
      ignored,
    ];

    test('allUnmatched：covered + uncovered（不含 matched / ignored）', () {
      expect(
        selectVeneraMatchPrecheckEntries(all, VeneraMatchBatchScope.allUnmatched)
            .map((e) => e.entryId),
        <String>['c', 'u', 'f', 'w', 'n'],
      );
    });

    test('covered / uncovered：按档位', () {
      expect(
        selectVeneraMatchPrecheckEntries(all, VeneraMatchBatchScope.covered)
            .map((e) => e.entryId),
        <String>['c', 'f', 'w', 'n'],
      );
      expect(
        selectVeneraMatchPrecheckEntries(all, VeneraMatchBatchScope.uncovered)
            .map((e) => e.entryId),
        <String>['u'],
      );
    });

    test('retryFailed：仅 failed / writeFailed 的 pending 行', () {
      expect(
        selectVeneraMatchPrecheckEntries(all, VeneraMatchBatchScope.retryFailed)
            .map((e) => e.entryId),
        <String>['f', 'w'],
      );
    });
  });

  group('runVeneraMatchPrecheck', () {
    test('空 entries → 没有问题', () {
      expect(runVeneraMatchPrecheck(entries: const []).hasIssues, isFalse);
    });

    test('源未启用 → sourceUnavailable（带显示名与可操作建议）', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(name: '停用甲', baselineSourceKey: 'jm'),
          _entry(entryId: 'e2', name: '停用乙', baselineSourceKey: 'jm'),
        ],
        probe: _probe(
          sourceEnabled: (key) => key != 'jm',
          sourceDisplayName: (key) => key == 'jm' ? 'JM 漫画' : key,
        ),
      );
      expect(result.issues, hasLength(1));
      final issue = result.issues.single;
      expect(issue.kind, VeneraMatchPrecheckIssueKind.sourceUnavailable);
      expect(issue.title, '有来源未启用或不可用');
      expect(issue.detail, contains('JM 漫画'));
      expect(issue.detail, contains('共 2 条'));
      expect(issue.suggestion, contains('设置 → 漫画源'));
      expect(issue.suggestion, contains('手动指定'));
      expect(issue.entryCount, 2);
      expect(issue.sampleNames, <String>['停用甲', '停用乙']);
    });

    test('JS 源未安装（resolveSource → null）→ sourceUnavailable', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(baselineSourceKey: 'custom_js_gone'),
        ],
        probe: _probe(resolveSource: (_) => null),
      );
      expect(result.issues.single.kind,
          VeneraMatchPrecheckIssueKind.sourceUnavailable);
      expect(result.issues.single.detail, contains('custom_js_gone'));
    });

    test('没有问题时 → 空；普通超时不算 Cloudflare / 限流', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(),
          _entry(
            entryId: 'e2',
            state: VeneraMatchState.uncovered,
            baselineSourceKey: null,
          ),
          _entry(
            entryId: 'e3',
            errorKind: VeneraMatchOutcome.failed,
            errorMessage: '连接超时',
          ),
        ],
        probe: _probe(),
      );
      expect(result.hasIssues, isFalse);
      expect(result.issues, isEmpty);
    });

    test('内置 NH 未登录（也没过盾）→ nhentaiNotLoggedIn，含登录入口与 cf_clearance', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(name: 'NH 条目', baselineSourceKey: 'nhentai'),
        ],
        probe: _probe(
          nhentaiStatus: () => const VeneraMatchNhentaiStatus(
            loggedIn: false,
            hasClearance: false,
          ),
        ),
      );
      final issue = result.issues.single;
      expect(issue.kind, VeneraMatchPrecheckIssueKind.nhentaiNotLoggedIn);
      expect(issue.title, '内置 Nhentai 未登录');
      expect(issue.detail, contains('cf_clearance'));
      expect(issue.detail, contains('Cloudflare'));
      expect(issue.suggestion, contains('在线搜索 → 账号'));
      expect(issue.suggestion, contains('手动指定'));
    });

    test('内置 NH 已登录但无过盾凭证 → nhentaiNoClearance', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(baselineSourceKey: 'nhentai'),
        ],
        probe: _probe(
          nhentaiStatus: () => const VeneraMatchNhentaiStatus(
            loggedIn: true,
            hasClearance: false,
          ),
        ),
      );
      final issue = result.issues.single;
      expect(issue.kind, VeneraMatchPrecheckIssueKind.nhentaiNoClearance);
      expect(issue.title, '内置 Nhentai 缺少过盾凭证');
      expect(issue.detail, contains('cf_clearance'));
    });

    test('内置 NH 已登录且有过盾凭证 → 无 NH 问题', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(baselineSourceKey: 'nhentai'),
        ],
        probe: _probe(
          nhentaiStatus: () => const VeneraMatchNhentaiStatus(
            loggedIn: true,
            hasClearance: true,
          ),
        ),
      );
      expect(result.hasIssues, isFalse);
    });

    test('uncovered 条目也会触发 NH 检查（自动搜索候选含内置 NH）', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(state: VeneraMatchState.uncovered, baselineSourceKey: null),
        ],
        probe: _probe(
          nhentaiStatus: () => const VeneraMatchNhentaiStatus(
            loggedIn: false,
            hasClearance: false,
          ),
        ),
      );
      expect(result.issues.single.kind,
          VeneraMatchPrecheckIssueKind.nhentaiNotLoggedIn);
    });

    test('内置 NH 不存在（nhentaiStatus 返回 null）→ 不报 NH 问题', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(state: VeneraMatchState.uncovered, baselineSourceKey: null),
        ],
        probe: _probe(),
      );
      expect(result.hasIssues, isFalse);
    });

    test('uncovered：内置 NH 未登录已被 runner 过滤（不可用）→ 不误报 NH 未登录', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(state: VeneraMatchState.uncovered, baselineSourceKey: null),
        ],
        probe: _probe(
          nhentaiStatus: () => const VeneraMatchNhentaiStatus(
            loggedIn: false,
            hasClearance: false,
          ),
          searchSourceUsable: (key) => key != 'nhentai',
        ),
      );
      expect(result.hasIssues, isFalse);
    });

    test('uncovered：4 个搜索源全不可用 → noSearchableSource', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(
            name: '未覆盖甲',
            state: VeneraMatchState.uncovered,
            baselineSourceKey: null,
          ),
          _entry(
            entryId: 'e2',
            name: '未覆盖乙',
            state: VeneraMatchState.uncovered,
            baselineSourceKey: null,
          ),
        ],
        probe: _probe(
          nhentaiStatus: () => const VeneraMatchNhentaiStatus(
            loggedIn: false,
            hasClearance: false,
          ),
          searchSourceUsable: (_) => false,
        ),
      );
      // 没有可用源：只报「没有可用的自动搜索来源」，不该再报 NH 未登录。
      final issue = result.issues.single;
      expect(issue.kind, VeneraMatchPrecheckIssueKind.noSearchableSource);
      expect(issue.title, '没有可用的自动搜索来源');
      expect(issue.entryCount, 2);
      expect(issue.detail, contains('4 个'));
      expect(issue.suggestion, contains('设置 → 漫画源'));
    });

    test('最近被 Cloudflare 人机验证 / HTTP 403 拦过 → cloudflareBlocked', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(
            name: '被盾一',
            errorKind: VeneraMatchOutcome.failed,
            errorMessage: 'NH 返回 Cloudflare 人机验证页',
          ),
          _entry(
            entryId: 'e2',
            name: '被盾二',
            errorKind: VeneraMatchOutcome.failed,
            errorMessage: '服务端返回异常状态（HTTP 403）',
          ),
        ],
        probe: _probe(),
      );
      final issue = result.issues.single;
      expect(issue.kind, VeneraMatchPrecheckIssueKind.cloudflareBlocked);
      expect(issue.title, '最近被 Cloudflare 拦截过');
      expect(issue.detail, contains('2 条'));
      expect(issue.entryCount, 2);
      expect(issue.suggestion, contains('仅重试失败'));
    });

    test('最近收到 HTTP 429 → rateLimited', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(
            errorKind: VeneraMatchOutcome.failed,
            errorMessage: '服务端返回异常状态（HTTP 429）：Too Many Requests',
          ),
        ],
        probe: _probe(),
      );
      final issue = result.issues.single;
      expect(issue.kind, VeneraMatchPrecheckIssueKind.rateLimited);
      expect(issue.title, '最近被站点限流');
      expect(issue.detail, contains('HTTP 429'));
      expect(issue.suggestion, contains('稍等'));
    });

    test('多个问题同时存在：按源 → 限流的顺序列出', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(
            name: '多问题',
            baselineSourceKey: 'jm',
            errorKind: VeneraMatchOutcome.failed,
            errorMessage: '服务端返回异常状态（HTTP 429）',
          ),
        ],
        probe: _probe(sourceEnabled: (_) => false),
      );
      expect(
        result.issues.map((i) => i.kind).toList(),
        <VeneraMatchPrecheckIssueKind>[
          VeneraMatchPrecheckIssueKind.sourceUnavailable,
          VeneraMatchPrecheckIssueKind.rateLimited,
        ],
      );
    });

    test('sampleNames 最多 3 个，entryCount 记全量', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          for (var i = 0; i < 5; i++)
            _entry(
              entryId: 'e$i',
              name: '条目$i',
              baselineSourceKey: 'jm',
              errorKind: VeneraMatchOutcome.failed,
              errorMessage: '超时',
            ),
        ],
        probe: _probe(sourceEnabled: (_) => false),
      );
      final issue = result.issues.single;
      expect(issue.entryCount, 5);
      expect(issue.sampleNames, hasLength(3));
      expect(issue.sampleNames, <String>['条目0', '条目1', '条目2']);
    });

    test('默认 probe 在无源注册表环境不误报（宽松判定）', () {
      final result = runVeneraMatchPrecheck(
        entries: <VeneraMatchEntry>[
          _entry(),
          _entry(
            entryId: 'e2',
            state: VeneraMatchState.uncovered,
            baselineSourceKey: null,
          ),
        ],
      );
      expect(result.hasIssues, isFalse);
    });
  });
}
