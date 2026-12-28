/// EH 磁力下载的**种子二级选择面板**（计划 84）。
///
/// ## 职责边界
///
/// 本文件只做"把一组 [EhTorrentInfo] 排好序、按确定格式展示、让用户选一条"，
/// **不发起任何请求、不入队、不碰 BT**：选中结果原样交回调用方
/// （`eh_comic_page_v2.dart` 的确认分发），由 83 的
/// `OnlineDownloadManager.enqueueEhentaiMagnet` 接管执行。
///
/// ## 为什么还要单独一层（而不是在「下载选项」弹窗里直接列种子）
///
/// 「下载选项」弹窗宽度固定、条目数不定；画廊可能有几十个种子，塞进去会挤爆，
/// 并与归档 `ExpansionTile` 的嵌套展开互相抢空间（84 §10 否决方案①）。
/// 因此第一层只决定"用什么方式下"，第二层才决定"下哪一个版本"。
///
/// ## 展示口径（跨端与测试确定性）
///
/// - `added` 是站点下发的 **unix 秒（无时区）**。若按本地时区渲染，同一份数据
///   在不同机器上会显示成不同时间、测试也无法精确断言 ⇒ 统一按 **UTC** 显示，
///   并显式带 `UTC` 后缀（用户能一眼看出这不是本地时间）。
/// - `contentBytes` 是字节整数 ⇒ 统一按 1024 进制格式化成 `296.1 MB` 形态，
///   避免把 310511523 这样的裸数字丢给用户。
/// - `seeds`/`leechers`/`completes` 是 P1 富化字段，**未富化时是 null**（80 明确
///   不许用 0 冒充）⇒ 无值就不显示，也不留占位，避免"做种 0"这种假信息。
library;

import 'package:flutter/material.dart';

import 'package:picakeep/network/eh_network/eh_torrent_models.dart';

/// 把 gdata 的 `added`（unix 秒）格式化成 `2025-03-04 05:06 UTC`。
///
/// `<= 0` 表示站点缺失/坏值（见 [EhTorrentInfo.added]）⇒ `时间未知`。
/// 只用纯整数运算，不依赖本地时区、不需要 `intl` 依赖，测试可精确断言。
String formatTorrentAdded(int unixSeconds) {
  if (unixSeconds <= 0) return '时间未知';
  // 上限保护：unix 秒远大于 8.64e12 时 DateTime 会溢出到异常年份，
  // 但更现实的问题是 HTML/脏数据把毫秒当秒传进来（1.7e12）。超过 9999 年
  // 一律按"未知"处理，宁可不显示也不显示一个乱七八糟的年份。
  if (unixSeconds > 253402300799) return '时间未知'; // 9999-12-31 23:59:59 UTC
  final time = DateTime.fromMillisecondsSinceEpoch(
    unixSeconds * 1000,
    isUtc: true,
  );
  final y = time.year.toString().padLeft(4, '0');
  final mo = time.month.toString().padLeft(2, '0');
  final d = time.day.toString().padLeft(2, '0');
  final h = time.hour.toString().padLeft(2, '0');
  final mi = time.minute.toString().padLeft(2, '0');
  return '$y-$mo-$d $h:$mi UTC';
}

/// 把字节数格式化成 1024 进制的人类可读大小（`296.1 MB` / `1.4 GB`）。
///
/// - 小于 1 KB 按整数字节显示（`0 B`、`512 B`），不出现 `0.5 KB` 这种噪声；
/// - 其余保留 1 位小数；**负数按 0 处理**（站点坏值兜底，不显示 `-1 B`）。
String formatTorrentBytes(int bytes) {
  const int kb = 1024;
  const int mb = kb * 1024;
  const int gb = mb * 1024;
  const int tb = gb * 1024;
  if (bytes <= 0) return '0 B';
  if (bytes < kb) return '$bytes B';
  if (bytes < mb) return '${(bytes / kb).toStringAsFixed(1)} KB';
  if (bytes < gb) return '${(bytes / mb).toStringAsFixed(1)} MB';
  if (bytes < tb) return '${(bytes / gb).toStringAsFixed(1)} GB';
  return '${(bytes / tb).toStringAsFixed(1)} TB';
}

/// 按"添加时间降序"排列种子，**不改入参列表**。
///
/// - `added <= 0`（未知）一律排在最后：用户最需要的是"最新上传"，时间未知的
///   条目无法参与先后比较，放前面会造成"看起来最新"的误导；
/// - 相等时用 `hash` 兜底升序，保证同一份数据在任何机器上顺序唯一确定
///   （gdata 返回顺序本身不承诺稳定）。
List<EhTorrentInfo> sortTorrentsByAddedDesc(List<EhTorrentInfo> torrents) {
  final sorted = List<EhTorrentInfo>.of(torrents);
  sorted.sort((a, b) {
    final aKnown = a.added > 0;
    final bKnown = b.added > 0;
    if (aKnown != bKnown) return aKnown ? -1 : 1;
    if (aKnown && bKnown && a.added != b.added) {
      return b.added.compareTo(a.added);
    }
    return a.hash.compareTo(b.hash);
  });
  return sorted;
}

/// 单个种子的副标题：`296.1 MB · 2025-03-04 05:06 UTC`，
/// 有富化统计时追加 ` · 做种 N / 下载 M`（无值不追加、不占位）。
String torrentSubtitle(EhTorrentInfo torrent) {
  final parts = <String>[
    formatTorrentBytes(torrent.contentBytes),
    formatTorrentAdded(torrent.added),
  ];
  final seeds = torrent.seeds;
  final leechers = torrent.leechers;
  if (seeds != null && leechers != null) {
    parts.add('做种 $seeds / 下载 $leechers');
  } else if (seeds != null) {
    parts.add('做种 $seeds');
  } else if (leechers != null) {
    parts.add('下载 $leechers');
  }
  return parts.join(' · ');
}

/// 种子的无障碍朗读文案快照：与可见的 `title + subtitle` 逐字一致。
///
/// `RadioListTile` 内部已有 `MergeSemantics`，会把 radio 选中态、`title` 与
/// `subtitle` 合并成一个可点节点；本函数把"用户可见的那两段文字"按同一顺序
/// 拼出来，作为**测试断言与文档的期望值来源**（避免在实现里再包一层
/// `Semantics`——那会覆盖掉"可点击/已选中"的角色信息，或造成重复朗读）。
String torrentSemanticsLabel(EhTorrentInfo torrent) =>
    '${torrent.name}\n${torrentSubtitle(torrent)}';

/// 种子二级选择面板（纯展示 + 选择，不做任何 IO）。
///
/// 选中结果通过 [onConfirm] 交回；`onConfirm` 与 `Navigator.pop` 二选一：
/// 本组件只调 [onConfirm]，由 [showEhMagnetSeedSheet] 负责关闭并回传。
class EhMagnetSeedSheet extends StatefulWidget {
  const EhMagnetSeedSheet({
    super.key,
    required this.torrents,
    required this.onConfirm,
    this.galleryTitle,
  });

  /// 待选种子（任意顺序，内部会按添加时间降序复制一份）。
  final List<EhTorrentInfo> torrents;

  /// 用户点「确认」时回调选中的种子；**只在点确认且确有选中项时调用一次**。
  final void Function(EhTorrentInfo torrent) onConfirm;

  /// 画廊标题，作为面板标题显示；为空时用「选择磁力种子」。
  final String? galleryTitle;

  @override
  State<EhMagnetSeedSheet> createState() => _EhMagnetSeedSheetState();
}

class _EhMagnetSeedSheetState extends State<EhMagnetSeedSheet> {
  late List<EhTorrentInfo> _sorted;

  /// 用 hash 而不是整条对象做主键：`EhTorrentInfo` 没实现 `==`，
  /// 用对象比较会退化成"同一条数据在两次复制后不相等"。
  String? _selectedHash;

  @override
  void initState() {
    super.initState();
    _sorted = sortTorrentsByAddedDesc(widget.torrents);
    _selectedHash = _sorted.isEmpty ? null : _sorted.first.hash;
  }

  @override
  void didUpdateWidget(covariant EhMagnetSeedSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 防御：列表被换掉时重算顺序与默认项，避免选中一个已经不存在的 hash。
    if (!identical(oldWidget.torrents, widget.torrents)) {
      _sorted = sortTorrentsByAddedDesc(widget.torrents);
      if (!_sorted.any((t) => t.hash == _selectedHash)) {
        _selectedHash = _sorted.isEmpty ? null : _sorted.first.hash;
      }
    }
  }

  EhTorrentInfo? get _selected {
    for (final torrent in _sorted) {
      if (torrent.hash == _selectedHash) return torrent;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final title = (widget.galleryTitle ?? '').trim();
    // 列表高度上限取屏高 60%：种子可能有几十条，超出就在面板内滚动；
    // 60% 留出标题与底部按钮，且不占满整屏（保留下方上下文可见）。
    final maxListHeight = MediaQuery.sizeOf(context).height * .6;
    final selected = _selected;
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text(
              title.isEmpty ? '选择磁力种子' : title,
              style: theme.textTheme.titleMedium,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (_sorted.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: Text(
                '暂无磁力种子',
                style: theme.textTheme.bodyMedium,
              ),
            )
          else
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxListHeight),
              child: RadioGroup<String>(
                groupValue: _selectedHash,
                onChanged: (value) {
                  if (value == null) return;
                  setState(() => _selectedHash = value);
                },
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: EdgeInsets.zero,
                  itemCount: _sorted.length,
                  itemBuilder: (context, index) {
                    final torrent = _sorted[index];
                    // 语义直接依赖 `RadioListTile` 自带的 `MergeSemantics`：
                    // 它会把 radio 的选中态 + `title` + `subtitle` 合并成**一个**
                    // 可点节点，读屏用户听到的就是可见文案（名称 + 大小 + 时间），
                    // 且不会因为额外包 `Semantics(excludeSemantics: true)` 而
                    // 丢掉"可点击/已选中"的角色信息。`torrentSemanticsLabel`
                    // 是这条合并结果的可断言快照（见测试）。
                    return RadioListTile<String>(
                      value: torrent.hash,
                      // 长名最多 2 行 + 省略号：单个种子名可能极长（站点允许
                      // 80+ 字符、含中文与方括号标签），不限制会把整行撑爆。
                      title: Text(
                        torrent.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(torrentSubtitle(torrent)),
                    );
                  },
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  // 空列表 / 选中项失效时禁用：不给"确认了一个不存在的东西"的机会。
                  onPressed: selected == null
                      ? null
                      : () => widget.onConfirm(selected),
                  child: const Text('确认'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 打开种子选择面板，返回用户选中的种子；取消 / 关闭返回 `null`。
///
/// `isScrollControlled: true` 必须保留：默认底部面板最大高度是屏高的 9/16，
/// 大字号下标题 + 若干行就会被压成截断形态（84 §9 风险表）。
/// `useSafeArea: true` 让底部按钮避开手势条/刘海。
Future<EhTorrentInfo?> showEhMagnetSeedSheet(
  BuildContext context, {
  required List<EhTorrentInfo> torrents,
  String? galleryTitle,
}) {
  return showModalBottomSheet<EhTorrentInfo>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    builder: (sheetContext) => EhMagnetSeedSheet(
      torrents: torrents,
      galleryTitle: galleryTitle,
      onConfirm: (torrent) => Navigator.of(sheetContext).pop(torrent),
    ),
  );
}
