// venera 匹配前预检（89 §14.16）。
//
// 目的：点「匹配全部未匹配 / 仅重试失败」前，按**当时的真实数据**检查几类会
// 让匹配白跑的问题，集中告诉用户并给出可操作的建议；用户选「仍然匹配」才
// 继续，没有问题时不打扰。
//
// 检查项：
// 1. 待匹配条目的基线来源未启用 / 未注册 / 未安装；
// 2. 会用到内置 Nhentai，但内置 NH 未登录或没有 Cloudflare 过盾凭证；
// 3. 待匹配条目最近一次是被 Cloudflare 人机验证 / HTTP 403 或 429 拦下的。
// 4. 未覆盖档条目要自动反向搜索，但候选的 4 个内置源现在一个都不可用。
//
// 纯函数：不碰网络、不写库、不读页面状态；所有探针可注入（见
// [VeneraMatchPrecheckProbe]），可脱离页面单测。

import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/foundation/venera_match_runner.dart'
    show VeneraMatchBatchScope;
import 'package:picakeep/foundation/venera_match_search.dart'
    show
        stripVeneraTitleForSearch,
        veneraSearchCandidateSourceKeys,
        veneraSearchSourceUsable;
import 'package:picakeep/foundation/venera_match_source_key.dart'
    show resolveVeneraDetailSourceKey;
import 'package:picakeep/foundation/venera_match_store.dart'
    show VeneraMatchEntry, VeneraMatchOutcome, VeneraMatchState;
import 'package:picakeep/network/cookie_jar.dart' show SingleInstanceCookieJar;

/// 预检问题分类（决定标题/建议的措辞，也便于测试断言）。
enum VeneraMatchPrecheckIssueKind {
  /// 基线来源未启用 / 未注册 / JS 源未安装。
  sourceUnavailable,

  /// 会用到内置 Nhentai，但内置 NH 未登录。
  nhentaiNotLoggedIn,

  /// 内置 NH 已登录，但 cookie 里没有 Cloudflare 过盾凭证（cf_clearance）。
  nhentaiNoClearance,

  /// 最近一次被 Cloudflare 人机验证 / HTTP 403 拦下。
  cloudflareBlocked,

  /// 最近一次收到 HTTP 429（请求过于频繁 / 限流）。
  rateLimited,

  /// 未覆盖档要自动反向搜索，但候选的 4 个内置源一个都不可用（未启用 / 未登录）。
  noSearchableSource,
}

/// 一条预检问题：标题 + 说明 + 可操作建议 + 涉及条目。
class VeneraMatchPrecheckIssue {
  final VeneraMatchPrecheckIssueKind kind;
  final String title;
  final String detail;
  final String suggestion;

  /// 涉及的待匹配条目数。
  final int entryCount;

  /// 涉及条目的目录名样本（最多 3 个，给弹窗直接展示）。
  final List<String> sampleNames;

  const VeneraMatchPrecheckIssue({
    required this.kind,
    required this.title,
    required this.detail,
    required this.suggestion,
    required this.entryCount,
    required this.sampleNames,
  });
}

/// 一次预检的结果（可能多个问题）。
class VeneraMatchPrecheckResult {
  final List<VeneraMatchPrecheckIssue> issues;

  const VeneraMatchPrecheckResult({required this.issues});

  static const VeneraMatchPrecheckResult empty =
      VeneraMatchPrecheckResult(issues: <VeneraMatchPrecheckIssue>[]);

  bool get hasIssues => issues.isNotEmpty;
}

/// 内置 NH 的登录 / 过盾状态快照；`null` 表示没有内置 NH（无从判断，不提示）。
class VeneraMatchNhentaiStatus {
  /// 内置 NH 是否已登录（`ComicSource.isLoggedIn`，登录页写入 `token`）。
  final bool loggedIn;

  /// cookie jar 里是否还有 `cf_clearance` 过盾凭证。
  final bool hasClearance;

  const VeneraMatchNhentaiStatus({
    required this.loggedIn,
    required this.hasClearance,
  });
}

/// 预检探针集合（生产用默认实现；测试可整体注入）。
class VeneraMatchPrecheckProbe {
  final bool Function(String detailSourceKey) sourceEnabled;
  final String? Function(String baselineSourceKey) resolveSource;
  final VeneraMatchNhentaiStatus? Function() nhentaiStatus;
  final String Function(String sourceKey) sourceDisplayName;
  final bool Function(String searchSourceKey) searchSourceUsable;

  const VeneraMatchPrecheckProbe({
    this.sourceEnabled = defaultVeneraPrecheckSourceEnabled,
    this.resolveSource = defaultVeneraPrecheckResolveSource,
    this.nhentaiStatus = defaultVeneraPrecheckNhentaiStatus,
    this.sourceDisplayName = defaultVeneraPrecheckSourceDisplayName,
    this.searchSourceUsable = defaultVeneraPrecheckSearchSourceUsable,
  });
}

/// 预检默认「源是否可用」：找不到源时按「注册表尚未就绪」放过，不误报。
///
/// 真实 App 的内置 6 源始终注册；未安装的 JS 源在 [resolveVeneraDetailSourceKey]
/// 一步已被判 null（`sourceUnavailable`），这里的 null 只会出现在注册表没加载
/// 完 / 单测环境里，宁可少提示也不误报。
bool defaultVeneraPrecheckSourceEnabled(String detailSourceKey) {
  try {
    final source = ComicSource.find(detailSourceKey);
    if (source == null) return true;
    return source.isEnabled;
  } catch (_) {
    return true;
  }
}

String? defaultVeneraPrecheckResolveSource(String baselineSourceKey) =>
    resolveVeneraDetailSourceKey(baselineSourceKey);

/// 内置 NH 状态：未注册 → null（不提示）；登录态看 `ComicSource.isLoggedIn`，
/// 过盾凭证看 cookie jar 里是否有非空 `cf_clearance`。
VeneraMatchNhentaiStatus? defaultVeneraPrecheckNhentaiStatus() {
  try {
    final source = ComicSource.find('nhentai');
    if (source == null) return null;
    var hasClearance = false;
    try {
      final jar = SingleInstanceCookieJar.instance;
      if (jar != null) {
        hasClearance = jar
            .loadForRequest(Uri.parse('https://nhentai.net/'))
            .any((cookie) =>
                cookie.name == 'cf_clearance' && cookie.value.isNotEmpty);
      }
    } catch (_) {
      // jar 未初始化 / 已关闭：按「没有凭证」处理，仍可提示登录态。
    }
    return VeneraMatchNhentaiStatus(
      loggedIn: source.isLoggedIn,
      hasClearance: hasClearance,
    );
  } catch (_) {
    return null;
  }
}

String defaultVeneraPrecheckSourceDisplayName(String sourceKey) {
  final raw = sourceKey.trim();
  if (raw.isEmpty) return '未知来源';
  try {
    final name = ComicSource.find(raw)?.name.trim() ?? '';
    if (name.isNotEmpty) return name;
  } catch (_) {
    // 注册表不可用 → 退回原始 key。
  }
  return raw;
}

/// 预检的「自动反向搜索源此刻是否可用」探针：与 runner 的 `_defaultSearchSourceUsable`
/// / `veneraSearchSourceUsable` 同口径（已启用、有搜索、需登录的已登录）。
///
/// 注册表里找不到源（源注册表未就绪 / 单测环境）时按**可用**放过——真实 App 的
/// 内置 4 源始终注册，找不到只可能是环境没加载完；宁可少提示也不误报
/// （与 [defaultVeneraPrecheckSourceEnabled] 同一取舍）。
bool defaultVeneraPrecheckSearchSourceUsable(String searchSourceKey) {
  try {
    final source = ComicSource.find(searchSourceKey);
    if (source == null) return true;
    return veneraSearchSourceUsable(source);
  } catch (_) {
    return true;
  }
}

/// 按批量范围挑出真正会被这次匹配处理的条目（与 runner 的 `_selectTargets` 同口径）。
List<VeneraMatchEntry> selectVeneraMatchPrecheckEntries(
  List<VeneraMatchEntry> all,
  VeneraMatchBatchScope scope,
) {
  switch (scope) {
    case VeneraMatchBatchScope.allUnmatched:
      return all.where((entry) => entry.isPending).toList(growable: false);
    case VeneraMatchBatchScope.covered:
      return all
          .where((entry) => entry.state == VeneraMatchState.covered)
          .toList(growable: false);
    case VeneraMatchBatchScope.uncovered:
      return all
          .where((entry) => entry.state == VeneraMatchState.uncovered)
          .toList(growable: false);
    case VeneraMatchBatchScope.retryFailed:
      return all
          .where((entry) =>
              entry.isPending &&
              (entry.lastErrorKind == VeneraMatchOutcome.failed ||
                  entry.lastErrorKind == VeneraMatchOutcome.writeFailed))
          .toList(growable: false);
  }
}

/// 最近一次错误里的限流 / Cloudflare 拦截（按真实错误文案匹配）。
///
/// 文案来源：`network_error_text.dart` 的「服务端返回异常状态（HTTP 429）」、
/// `online_source_error_hints.dart` 的「NH 返回 Cloudflare 人机验证页」、
/// `online_source_error.dart` 的「站点返回了 Cloudflare 人机验证页」。
final RegExp _rateLimitPattern = RegExp(
  r'http\s*429|\b429\b|too many requests|请求过于频繁|限流',
  caseSensitive: false,
);
final RegExp _cloudflarePattern = RegExp(
  r'cloudflare|人机验证|challenge|http\s*403|\b403\b',
  caseSensitive: false,
);

/// 跑一次预检：返回全部问题（空列表 = 没有问题，可直接开始匹配）。
///
/// [entries] 必须已经按本次范围筛过（用 [selectVeneraMatchPrecheckEntries]）；
/// 这里只做判定，不读取库。
VeneraMatchPrecheckResult runVeneraMatchPrecheck({
  required List<VeneraMatchEntry> entries,
  VeneraMatchPrecheckProbe probe = const VeneraMatchPrecheckProbe(),
}) {
  if (entries.isEmpty) return VeneraMatchPrecheckResult.empty;

  final unavailableNames = <String>[];
  final unavailableLabels = <String>{};
  final nhentaiNames = <String>[];
  final cloudflareNames = <String>[];
  final rateLimitedNames = <String>[];
  final noSearchableNames = <String>[];

  for (final entry in entries) {
    switch (entry.state) {
      case VeneraMatchState.covered:
        final raw = entry.baselineSourceKey?.trim() ?? '';
        if (raw.isNotEmpty) {
          String? resolved;
          try {
            resolved = probe.resolveSource(raw);
          } catch (_) {
            resolved = null;
          }
          var available = false;
          if (resolved != null) {
            try {
              available = probe.sourceEnabled(resolved);
            } catch (_) {
              available = true;
            }
          }
          if (!available) {
            unavailableNames.add(entry.directoryName);
            try {
              unavailableLabels.add(probe.sourceDisplayName(raw));
            } catch (_) {
              unavailableLabels.add(raw);
            }
          } else if (resolved == 'nhentai') {
            nhentaiNames.add(entry.directoryName);
          }
        }
      case VeneraMatchState.uncovered:
        // 未覆盖档自动搜索的候选源固定是内置 4 源（按标题语言排序），但 runner
        // 只会拿**可用**的源去搜（`veneraSearchSourceUsable`：已启用、有搜索、
        // 需登录的已登录）；被过滤掉的源（如未登录的内置 NH）不会真正被用到。
        // 所以这里按可用性过滤后再判：只有可用候选里含 nhentai 才算「会用到 NH」，
        // 一个可用源都没有 → 那些条目会直接 `noSearchableSource`，应提前提示。
        final stripped = stripVeneraTitleForSearch(entry.directoryName);
        if (stripped.isEmpty) {
          // 剥完为空 → runner 直接 noMatch「标题难以辨认」，不走搜索源，不判。
          break;
        }
        final available = <String>[];
        for (final key in veneraSearchCandidateSourceKeys(stripped)) {
          bool usable;
          try {
            usable = probe.searchSourceUsable(key);
          } catch (_) {
            usable = true;
          }
          if (usable) available.add(key);
        }
        if (available.isEmpty) {
          noSearchableNames.add(entry.directoryName);
        } else if (available.contains('nhentai')) {
          nhentaiNames.add(entry.directoryName);
        }
      case VeneraMatchState.matched:
      case VeneraMatchState.ignored:
        break;
    }

    final message = entry.lastErrorMessage ?? '';
    if (message.isNotEmpty) {
      if (_rateLimitPattern.hasMatch(message)) {
        rateLimitedNames.add(entry.directoryName);
      } else if (_cloudflarePattern.hasMatch(message)) {
        cloudflareNames.add(entry.directoryName);
      }
    }
  }

  final issues = <VeneraMatchPrecheckIssue>[];

  if (unavailableNames.isNotEmpty) {
    final labels = unavailableLabels.toList()..sort();
    issues.add(VeneraMatchPrecheckIssue(
      kind: VeneraMatchPrecheckIssueKind.sourceUnavailable,
      title: '有来源未启用或不可用',
      detail: '涉及的来源：${labels.join('、')}；共 ${unavailableNames.length} 条。'
          '这些条目会直接按「来源未启用或不可用」结束，不会自动匹配。',
      suggestion: '先到「设置 → 漫画源」启用或安装对应来源；'
          '或对相应条目用「手动指定」选一个可用来源。',
      entryCount: unavailableNames.length,
      sampleNames: _samples(unavailableNames),
    ));
  }

  if (nhentaiNames.isNotEmpty) {
    VeneraMatchNhentaiStatus? status;
    try {
      status = probe.nhentaiStatus();
    } catch (_) {
      status = null;
    }
    if (status != null) {
      if (!status.loggedIn) {
        final clearHint = status.hasClearance
            ? ''
            : '，也没有 Cloudflare 过盾凭证（cf_clearance）';
        issues.add(VeneraMatchPrecheckIssue(
          kind: VeneraMatchPrecheckIssueKind.nhentaiNotLoggedIn,
          title: '内置 Nhentai 未登录',
          detail: '本次待匹配条目会用到（或自动搜索可能用到）内置 Nhentai'
              '（共 ${nhentaiNames.length} 条），但内置 Nhentai 尚未登录$clearHint，'
              '请求可能被 Cloudflare 人机验证拦截。',
          suggestion: '到「在线搜索 → 账号」登录内置 Nhentai；'
              '或用手动指定改用已登录的 JS 源（例如你已登录的 Nhentai JS 源）。',
          entryCount: nhentaiNames.length,
          sampleNames: _samples(nhentaiNames),
        ));
      } else if (!status.hasClearance) {
        issues.add(VeneraMatchPrecheckIssue(
          kind: VeneraMatchPrecheckIssueKind.nhentaiNoClearance,
          title: '内置 Nhentai 缺少过盾凭证',
          detail: '内置 Nhentai 已登录，但 cookie 里没有 cf_clearance 过盾凭证'
              '（共 ${nhentaiNames.length} 条涉及内置 Nhentai），'
              '请求可能被 Cloudflare 人机验证拦截。',
          suggestion: '到「在线搜索 → 账号」重新登录内置 Nhentai 完成人机验证；'
              '或用手动指定改用已登录的 JS 源。',
          entryCount: nhentaiNames.length,
          sampleNames: _samples(nhentaiNames),
        ));
      }
    }
  }

  if (noSearchableNames.isNotEmpty) {
    issues.add(VeneraMatchPrecheckIssue(
      kind: VeneraMatchPrecheckIssueKind.noSearchableSource,
      title: '没有可用的自动搜索来源',
      detail: '有 ${noSearchableNames.length} 条未覆盖条目要走自动反向搜索，但候选的 4 个'
          '内置源（picacg / jm / ehentai / nhentai）当前一个都不可用'
          '（未启用，或需要登录而尚未登录），这些条目会直接按「没有可用的搜索来源」失败。',
      suggestion: '到「设置 → 漫画源」启用并登录相应来源；'
          '或对相应条目用「手动指定」换一个可用来源。',
      entryCount: noSearchableNames.length,
      sampleNames: _samples(noSearchableNames),
    ));
  }

  if (cloudflareNames.isNotEmpty) {
    issues.add(VeneraMatchPrecheckIssue(
      kind: VeneraMatchPrecheckIssueKind.cloudflareBlocked,
      title: '最近被 Cloudflare 拦截过',
      detail: '最近一次匹配有 ${cloudflareNames.length} 条被 Cloudflare '
          '人机验证页 / HTTP 403 拦下，重试前建议先处理登录或过盾。',
      suggestion: '稍后重试、切换网络或代理节点；'
          '或先登录内置 Nhentai、改用手动指定换 JS 源，再「仅重试失败」。',
      entryCount: cloudflareNames.length,
      sampleNames: _samples(cloudflareNames),
    ));
  }

  if (rateLimitedNames.isNotEmpty) {
    issues.add(VeneraMatchPrecheckIssue(
      kind: VeneraMatchPrecheckIssueKind.rateLimited,
      title: '最近被站点限流',
      detail: '最近一次匹配有 ${rateLimitedNames.length} 条收到 HTTP 429'
          '（请求过于频繁），立即重试很可能继续被拦。',
      suggestion: '稍等一会儿再重试，或减少一次匹配的条目数。',
      entryCount: rateLimitedNames.length,
      sampleNames: _samples(rateLimitedNames),
    ));
  }

  return VeneraMatchPrecheckResult(
    issues: List<VeneraMatchPrecheckIssue>.unmodifiable(issues),
  );
}

List<String> _samples(List<String> names) => names.length <= 3
    ? List<String>.unmodifiable(names)
    : List<String>.unmodifiable(names.take(3));
