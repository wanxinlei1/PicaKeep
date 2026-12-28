/// 探索页面的公共零件：错误视图、登录提示、选项条、屏蔽解析器。
///
/// 抽出来的目的：首页 / 分类页 / 结果页三处需要同一套外观与同一份屏蔽语义，
/// 分散实现会出现"某个页面忘了更新屏蔽词"这类静默不一致。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/pages/accounts/account_page_route.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:picakeep/pages/online_comic/online_source_diagnostics.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/tools/translations.dart';

const blockingTranslationPending = '__tag_translation_pending__';

/// 通用错误视图。
///
/// [title] 与 [onOpenWeb] 都是可选的**纯增量**：不传时外观与改动前完全一致
/// （其它源/其它调用点不应被本次 NH 接入影响）；传了 [onOpenWeb] 才渲染
/// 「网页排查」按钮。
Widget exploreErrorView({
  required String error,
  required Future<void> Function() onRetry,
  VoidCallback? onOpenWeb,
  String? title,
}) {
  return Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline, size: 40),
          const SizedBox(height: 12),
          if (title != null) ...[
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
          ],
          Text(error, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                onPressed: () => onRetry(),
                icon: const Icon(Icons.refresh),
                label: const Text('重试'),
              ),
              if (onOpenWeb != null)
                OutlinedButton.icon(
                  onPressed: onOpenWeb,
                  icon: const Icon(Icons.open_in_browser),
                  label: const Text('网页排查'),
                ),
            ],
          ),
        ],
      ),
    ),
  );
}

/// explore 三入口（结果列表 / 分区 / 概览分页页脚）统一的「网页排查」判断。
///
/// 行动集合是唯一的**行动**来源、`diagnosticUrl` 是唯一的**地址**来源，两者必须
/// 同时成立。口径（64 §11 G4 复审裁定，按计划 §7.1 #8 优先）：
/// - `context: list` 的 `network` 由 [onlineSourceErrorFromExplore] 补上
///   `openWebDiagnostics`，能打开站点首页 / API 文档做诊断；
/// - `continuationExpired` / `rateLimited` 等行动集合不含网页排查的 kind 不显示；
/// - 详情页的 network 仍不给网页排查（T2 裁定），不经过本函数。
///
/// 三处渲染都必须用本函数，禁止某处只看 URL、某处只看 actions（否则同一错误
/// 会出现「列表有按钮、页脚没按钮」的分裂）。
bool exploreErrorHasWebDiagnostics(OnlineSourceError error) =>
    error.diagnosticUrl != null &&
    error.actions.contains(OnlineSourceErrorAction.openWebDiagnostics);

/// 探索**列表加载失败**的生产错误视图（首页概览 / 结果页 / 分页）。
///
/// - 登记了诊断能力的源（nhentai / pixiv / ehentai）：`ExploreError` → 中文
///   title/message，并按 [exploreErrorHasWebDiagnostics] 给出「网页排查」
///   （URL 只来自 `onlineSourceDiagnosticUrl`）。
/// - 未登记能力的源：**原样**走 [exploreErrorView]，不换文案、不加按钮，
///   保证其它源行为与改动前一致（计划 §P0-6 的防回归契约）。
Widget exploreListErrorView({
  required String sourceKey,
  required ExploreError error,
  required Future<void> Function() onRetry,
  String? itemId,
  BuildContext? context,
}) {
  if (!hasOnlineSourceDiagnostics(sourceKey)) {
    return exploreErrorView(error: error.message, onRetry: onRetry);
  }
  final mapped = onlineSourceErrorFromExplore(
    sourceKey: sourceKey,
    // 列表/分页场景：404 一律按「接口不可用」而不是「作品不存在」。
    context: OnlineSourceErrorContext.list,
    error: error,
    itemId: itemId,
  );
  final diagnosticUrl = mapped.diagnosticUrl;
  final canOpenWeb = exploreErrorHasWebDiagnostics(mapped);
  return exploreErrorView(
    title: mapped.title,
    error: mapped.message,
    onRetry: onRetry,
    onOpenWeb: !canOpenWeb
        ? null
        : () {
            final target = context ?? exploreGlobalContext();
            if (target == null) return;
            unawaited(openOnlineSourceWebDiagnostics(target, diagnosticUrl!));
          },
  );
}

/// 未登录源：说明 + 账号管理入口。**不发送列表请求**。
Widget exploreLoginRequiredView({
  required String sourceName,
  required Future<void> Function() onManageAccounts,
}) {
  return Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.lock_outline, size: 40),
          const SizedBox(height: 12),
          Text('$sourceName 需要登录后才能浏览', textAlign: TextAlign.center),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: () => onManageAccounts(),
            child: Text('账号管理'.tl),
          ),
        ],
      ),
    ),
  );
}

/// 选项条（榜期 / 排序）。
Widget exploreOptionBar({
  required List<ExploreOption> options,
  required String? selectedId,
  required void Function(String optionId) onSelected,
}) {
  return SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    child: Row(
      children: [
        for (final option in options)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ChoiceChip(
              label: Text(option.label),
              selected: option.id == selectedId,
              onSelected: (_) => onSelected(option.id),
            ),
          ),
      ],
    ),
  );
}

/// 入口说明条（例如「榜单固定来自表站」）。
Widget exploreHintBar(BuildContext context, String text) {
  return Container(
    width: double.infinity,
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodySmall,
    ),
  );
}

/// 打开账号管理容器（await 整个容器关闭）。
Future<void> showExploreAccountsPage(BuildContext context) {
  return showAccountsPage(context);
}

/// 构造探索列表的屏蔽判定器；没有屏蔽词时返回 null（不做过滤）。
///
/// 语义对照原项目 `comic_tile.dart: isBlocked`；翻译只在**启用翻译的源**上参与
/// 匹配，且走已带缓存的 [translateOnlineTag]（不在每次 build 重扫整表）。
ExploreBlockingResolverBuilder? buildExploreBlockingResolver() {
  final keywords = readBlockingKeywords();
  if (keywords.isEmpty) return null;
  return (BaseComic comic) {
    if (needsBlockingTranslation(comic)) return blockingTranslationPending;
    return findBlockingKeyword(
      comic,
      keywords: keywords,
      translateTag: comic.enableTagsTranslation ? translateOnlineTag : null,
    );
  };
}

typedef ExploreBlockingResolverBuilder = String? Function(BaseComic comic);

/// 入口描述：把结构化入口翻译成展示用标题（唯一入口 label 已足够，保留常量便于统一）。
String exploreEntryTitle(ExploreEntry entry) => entry.label;

/// 账号变更后重新读取"源是否可用"。
bool exploreSourceLoggedIn(String sourceKey) =>
    ComicSource.find(sourceKey)?.isLoggedIn ?? false;

/// 当前 App 上下文（探索页统一从 App 取，避免 await 后使用已失效的页面 context）。
BuildContext? exploreGlobalContext() => App.globalContext;
