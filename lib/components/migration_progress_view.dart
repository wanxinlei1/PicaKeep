/// 迁移进度统一视图（077 P1 / 079 P0-2..P0-4 / 080 P0）。
///
/// 唯一进度内容组件：`PkProgressBar`（4dp 胶囊）+ 文案在上。四个迁移入口
/// 的进行态都复用它，不另造第二套进度条/文案。
///
/// ## 079 为什么改成"固定槽位"
///
/// 真机上这个对话框"一跳一跳"：宽度取最长子项、高度取行数。旧实现用 4 组
/// `if` 增删行（条数 / 任务字节 / 速度 / 文件名+条目字节），于是文件名一长就
/// 撑宽、字节行一出现就变高。
///
/// 现在每一行都是**固定高度槽位**（空值占位，`if` 只决定"这一行是否存在"，
/// 且只由构造参数决定，绝不随进度变），文本一律单行省略；宽度由
/// `migration_progress_dialog.dart` 的 `migrationDialogContentWidth` 定死。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:picakeep/components/progress_bar.dart';
import 'package:picakeep/components/smooth_migration_count.dart';
import 'package:picakeep/foundation/migration_task.dart';

/// 固定槽位的基准高度（未放大字体时）。
double _slotBase(bool compact, bool medium) =>
    compact ? 16.0 : (medium ? 20.0 : 18.0);

/// 槽位高度：按 `textScaler` 放大，保证大字体下不裁切、小字体下不塌。
double _slotHeight(
  BuildContext context, {
  required bool compact,
  bool medium = false,
}) {
  final scaled =
      MediaQuery.textScalerOf(context).scale(medium && !compact ? 14 : 12);
  return math.max(_slotBase(compact, medium), scaled * 1.35);
}

/// 固定高度槽位：内容为空时也占位，**不允许调用方用 if 增删行**。
Widget _slot(
  BuildContext context, {
  required bool compact,
  bool medium = false,
  Widget? child,
}) {
  return SizedBox(
    height: _slotHeight(context, compact: compact, medium: medium),
    width: double.infinity,
    child: Align(
      alignment: Alignment.centerLeft,
      child: child ?? const SizedBox.shrink(),
    ),
  );
}

class MigrationProgressView extends StatelessWidget {
  const MigrationProgressView({
    super.key,
    required this.progress,
    required this.value,
    required this.stageLabel,
    this.showItemCount = true,
    this.showByteTotals = true,
    this.showRemainingTotals = false,
    this.showFileProgressCount = false,
    this.showEntryBytes = false,
    this.compact = false,
    this.notice,
  });

  final MigrationProgress? progress;

  /// 0..1；`null` = 不确定态（`PkProgressBar` 扫动）。
  final double? value;

  final String stageLabel;

  /// M2 的 `completed/total` 是阶段索引（1/6），不是条数，调用方传 false。
  final bool showItemCount;

  /// M3/M4 没有任务级字节总量，传 false；当前文件字节仍显示。
  final bool showByteTotals;

  /// M4（下载目录迁移）专用的 TwinTrack 同款两行：
  /// `剩余文件: N (剩余字节/总字节)` + `速度: 12.34M/s`。
  ///
  /// 为什么单开一个开关而不复用 [showByteTotals]：另外三条链路（M1/M2/M3）
  /// 的字节行是「已处理 / 总量」，M4 要的是 TwinTrack 的「剩余 / 总量」口径
  /// 外加固定标签的两行，语义不同，合并会让另外三条链路跟着变形。
  ///
  /// 与 [showByteTotals] 同时为真时只渲染本形态（不会出两行字节）。
  final bool showRemainingTotals;

  /// Pixiv 整库迁移的实际文件计数。扫描/复制按已完成数增长，
  /// 清理按剩余数减少；数字复用 [SmoothMigrationCountText] 插值。
  /// 它不改变 Pixiv 原有的字节、速度与终态文案。
  final bool showFileProgressCount;

  /// 当前文件字节是否显示。默认 false（四个入口都不传）；
  /// true 时并入文件名行尾的固定宽段，**不单独占一行**。
  final bool showEntryBytes;

  final bool compact;

  /// 通知权限提示（079 P1-4）；`null` = 不显示。
  ///
  /// 这是**唯一**允许"按值出现"的行：同一次迁移最多插入一次（见
  /// `MigrationNotificationController.ensureNotificationNotice`）。
  final String? notice;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final p = progress;
    final stage = p?.stage;
    // M4 的百分比未知时写「统计中」而不是「计算中」：它只会在预扫/首帧出现，
    // 那时确实在统计；「计算中」暗示马上算得出来，统计可能要跑几分钟。
    final percent = stage == 'preparing'
        ? '准备中'
        : value == null
            ? (showRemainingTotals ? '统计中' : '计算中')
            : '${(value! * 100).round()}%';
    final gap = compact ? 4.0 : 8.0;
    final terminal = stage == 'done' || stage == 'failed';
    // 收尾态：非终态、字节已经搬完、但还在清理/发布阶段 —— 没有字节流动，
    // 不能写"计算中"（否则 M4 的 cleaningUp / M2 的 published 会在最后 10%
    // 复现用户截图里的那句自相矛盾）。
    //
    // 079 复查 should 5：**收尾阶段同样算"字节工作已结束"**，不再要求
    // `processedBytes >= totalBytes`。原因很具体：清理阶段若有 failed 条目
    // （删源失败/复核不匹配），`processed < total` 恒成立，旧判据就会在"正在
    // 清理旧目录"下面写"速度计算中" —— 而清理阶段本来一个字节都不流动，
    // 那是**假话**（078 R-P0-7d 已承认"结束时 processed < total"是允许的）。
    // 判据因此改成"阶段已经进入收尾 + 总量已知"，`totalBytes == 0`（未知）
    // 仍走"计算中"，保持诚实。
    final inWindDown = _isWindDownStage(stage);
    final byteWorkDone = !terminal &&
        p != null &&
        p.totalBytes > 0 &&
        (inWindDown || p.processedBytes >= p.totalBytes);
    // `null` = 没有"状态话术"，速度槽位照常写数字（或「—」）。
    final statusText = _statusText(
      stage: stage,
      showItemCount: showItemCount,
      byteWorkDone: byteWorkDone,
      progress: p,
    );
    final small = theme.textTheme.bodySmall;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _slot(
          context,
          compact: compact,
          medium: true,
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  stageLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  softWrap: false,
                  style: compact ? small : null,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                percent,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                softWrap: false,
                style: compact ? small : null,
              ),
            ],
          ),
        ),
        SizedBox(height: compact ? 4 : 6),
        // 112：**用 PkProgressBar 的默认配置**，不传 motion / smoothingTau。
        //
        // ## 为什么是默认（而不是自调参数）
        //
        // 下载管理器（`downloading_page.dart:442`）、AI 下载列表
        // （`ai_download_list_page.dart:545`）、导出页（`download_export_page.dart:362`）
        // **全部没传 motion**，即统一 `smooth` + `smoothingTau = 250 ms`。
        // 迁移进度条如果不特殊化，观感与其他三处完全一致；特殊化会让人怀疑
        // 「为什么这里不一样」，且以后改默认值时漏一个地方。
        //
        // ## 历史沿革（别再走回头路）
        //
        // - 108 曾改成 `immediate`（−554 ms）：`immediate` 是「直接跳到目标值」，
        //   而 sendfile 后每个文件只回调一次 ⇒ 1070 个台阶直接跳，用户反馈
        //   「不平滑」/「一段一段的」。**已回退。**
        // - 中途试过 `smooth` + `tau = 100 ms`：确实更快，但与其他页面不一致。
        // - 用户明确表态「付出 500 ms 可以接受」，故选默认值，观感优先。
        PkProgressBar(value: value, height: 4),
        // 122：**只显示大小，不显示条目数**（对齐 TwinTrack 的进度面板）。
        //
        // 用户两次反馈：这里不该出现「33 / 95」这种条目计数。
        // 理由不只是观感 —— 条目大小差 1.7 万倍，条目数走完一半时字节可能
        // 只走了 16%，拿它当进度是**误导**；而进度条本身早已按字节画。
        //
        // TwinTrack 的面板只有「百分比 / 速度 / ETA」，没有条目计数；
        // 这里同样只留一行字节总量，未知总量时给「正在统计大小…」。
        if (showRemainingTotals) ...<Widget>[
          // ===== M4：TwinTrack 同款两行 =====
          //
          // 固定两个槽位、恒有字（`—` / `统计中`），行数不随进度变。
          SizedBox(height: gap),
          _slot(
            context,
            compact: compact,
            child: _remainingLine(p, small),
          ),
          SizedBox(height: gap),
          _slot(
            context,
            compact: compact,
            child: Text(
              _speedLine(stage: stage, progress: p),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              softWrap: false,
              style: small,
            ),
          ),
        ] else ...<Widget>[
          if (showByteTotals) SizedBox(height: gap),
          if (showByteTotals)
            _slot(
              context,
              compact: compact,
              child: p == null
                  ? null
                  : Text(
                      (stage == 'done' || stage == 'failed')
                          ? ''
                          : (p.totalBytes > 0
                              ? '${_formatBytes(p.processedBytes)} / ${_formatBytes(p.totalBytes)}'
                              : '正在统计大小…'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                      style: small,
                    ),
            ),
          SizedBox(height: gap),
          _slot(
            context,
            compact: compact,
            // `p == null`（刚 begin、还没 report 的第一帧）仍写"计算中"：
            // 高度不变，且不伪造 0 B/s。
            //
            // `statusText == null` 表示"没有状态话术"，这一槽位回归纯速度文案。
            child: Text(
              statusText ?? _formatSpeed(p?.bytesPerSecond),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              softWrap: false,
              style: small,
            ),
          ),
        ],
        // 125：**不再显示当前条目名**。4 个 worker 各自推进不同条目，名字
        // 会被轮流覆盖，UI 上表现为「两条名字来回闪」；而 TwinTrack 的进度
        // 面板只有「百分比 / 速度 / ETA」，同样没有文件名。
        // 需要定位具体条目时看日志：
        // `picakeep-log-*.txt` 里有失败项与当前条目。
        if (showFileProgressCount) ...<Widget>[
          SizedBox(height: gap),
          _slot(
            context,
            compact: compact,
            child: _fileProgressLine(p, small),
          ),
        ],
        if (notice != null) ...<Widget>[
          SizedBox(height: gap),
          _slot(
            context,
            compact: compact,
            child: Text(
              notice!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              softWrap: false,
              style: small?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
        ],
      ],
    );
  }
}

Widget _fileProgressLine(MigrationProgress? p, TextStyle? style) {
  if (p == null || p.stage == 'preparing') {
    final scanned = p?.unit == MigrationUnit.files ? p!.completed : 0;
    return SmoothMigrationCountText(
      key: const ValueKey('pixiv-scanned-count'),
      value: scanned,
      formatter: (count) => '已扫描 $count 个文件',
      style: style,
    );
  }
  if (p.unit != MigrationUnit.files || p.total <= 0) {
    return const SizedBox.shrink();
  }
  if (p.stage == 'cleaning') {
    return SmoothMigrationCountText(
      key: const ValueKey('pixiv-cleaning-count'),
      value: p.remainingItems,
      formatter: (count) => '剩余文件: $count',
      style: style,
    );
  }
  if (p.stage == 'copy') {
    return SmoothMigrationCountText(
      key: const ValueKey('pixiv-copy-count'),
      value: p.completed,
      formatter: (count) => '已复制 $count / ${p.total} 个文件',
      style: style,
    );
  }
  return const SizedBox.shrink();
}

/// 收尾阶段：字节已搬完、只剩删源/发布/落账，没有字节流动。
///
/// 覆盖 M4 的 `cleaningUp` 与 M2 的 `published`/`cleaning`/`cleaned`/`rebased`。
bool _isWindDownStage(String? stage) => switch (stage) {
      'cleaningUp' ||
      'published' ||
      'cleaning' ||
      'cleaned' ||
      'rebased' =>
        true,
      _ => false,
    };

/// 状态槽位的文案；`null` = **没有状态话术**，由调用方回落成纯速度。
///
/// 终态**不得**再调用 `_formatSpeed/_formatEta`：`finish()` 会把 rates 清成
/// `null`（077 契约：不显示假速度），于是旧实现在"完成 100%"下面写
/// "速度计算中 · 剩余时间计算中" —— 自相矛盾。
String? _statusText({
  required String? stage,
  required bool showItemCount,
  required bool byteWorkDone,
  required MigrationProgress? progress,
}) {
  if (stage == 'preparing') return '正在检查空间、下载记录和目标目录';
  if (stage == 'done') {
    // M2 的 total 是**阶段数**（`kPixivRootMoveStages.length == 6`），不是条目数；
    // 只有调用方声明"这条数就是条目"（`showItemCount == true`）时才带数字。
    //
    // 单位跟 `MigrationProgress.unit` 走：M4 的 total 是**文件数**（引擎口径），
    // 写「N 个文件」；其余链路仍是「N 项」。
    final withCount = showItemCount && progress != null && progress.total > 0;
    if (!withCount) return '已完成';
    final unit = progress.unit == MigrationUnit.files ? '个文件' : '项';
    return '已完成 · 共 ${progress.total} $unit';
  }
  if (stage == 'failed') return '已失败';
  if (byteWorkDone) return '正在收尾';
  // 统计阶段：壳显式把速度/ETA 置 null（`MigrationProgress.isCollectingStats`），
  // 这里不能退回"速度计算中" —— 统计可能要跑几分钟，那句话说出去像马上就好。
  // 收尾阶段（cleaningUp/published/...）即使字节计数都是 0 也**不算**统计：
  // 那时没有字节在动，也不是在统计什么，"统计中"同样是一句假话。
  if (!_isWindDownStage(stage) && (progress?.isCollectingStats ?? false)) {
    return '统计中';
  }
  // 130：**只显示速度，不显示剩余时间**（对齐 MT 的复制对话框）。
  //
  // MT 那里只有「剩余项 + 速度」，没有 ETA。本机（Android 14 / FUSE）吞吐抖动
  // 极大（同一数据集实测 15–75 MB/s），ETA 既不准又频繁落回「剩余时间计算中」，
  // 比不显示更糟。`_formatEta` 因此不再被引用。
  return null;
}

/// M4 第一行：`剩余文件: N (剩余字节/总字节)`，照 TwinTrack 的 `_remainingText`。
///
/// **只有 M4 用这一行**（`showRemainingTotals`），而 M4 的 `total` 单位已经统一
/// 成**文件数**（快路径与条目级路径同口径），所以写「剩余文件」而不是「剩余项」：
/// 3 万文件的库上把文件数说成"项"会差一个数量级。
///
/// **括号里是「剩余 / 总」，不是「已传 / 总」**（TwinTrack 07 号复核纠正的
/// 第一硬伤）。没有数据时给「统计中」，**绝不写 0 / 0 B**：
/// - 文件总数未知（`total <= 0`）→ `剩余文件: 统计中`；
/// - 字节总量未知（`totalBytes <= 0`）→ `剩余文件: N (统计中)`（文件数仍真实）；
/// - 终态 → `剩余文件: —`（任务已结束，剩余量没有意义）；
/// - 刚 begin 还没有进度帧（`p == null`）→ `剩余文件: 统计中`。
Widget _remainingLine(MigrationProgress? p, TextStyle? style) {
  if (p == null) {
    return SmoothMigrationCountText(
      key: const ValueKey('migration-scanned-count'),
      value: 0,
      formatter: (count) => '已扫描 $count 个文件',
      style: style,
    );
  }
  if (p.stage == 'done' || p.stage == 'failed') {
    return Text('剩余文件: —', style: style);
  }
  if (p.stage == 'scanning' || p.stage == 'preparing') {
    return SmoothMigrationCountText(
      key: const ValueKey('migration-scanned-count'),
      value: p.completed,
      formatter: (count) => '已扫描 $count 个文件',
      style: style,
    );
  }
  if (p.total <= 0) return Text('剩余文件: 统计中', style: style);
  return SmoothMigrationCountText(
    key: const ValueKey('migration-remaining-count'),
    value: p.remainingItems,
    formatter: (remaining) => p.totalBytes <= 0
        ? '剩余文件: $remaining (统计中)'
        : '剩余文件: $remaining '
            '(${_formatBytes(p.remainingBytes)}/${_formatBytes(p.totalBytes)})',
    style: style,
  );
}

/// M4 第二行：`速度: 12.34M/s`（1024 进制、固定 2 位小数，照 TwinTrack
/// `formatSpeed`）。
///
/// 没有字节流动时**不说 0 B/s**：
/// - 清理/发布等收尾阶段 → 冻结显示**上一次真实速度**（`lastKnownBytesPerSecond`）；
/// - 从未有过速度 → `速度: —`；
/// - 统计阶段 → `速度: 统计中`；
/// - 运行中但窗口还没攒够样本 → `速度: —`（诚实：还不知道）。
String _speedLine({
  required String? stage,
  required MigrationProgress? progress,
}) {
  if (stage == 'done' || stage == 'failed') return '速度: —';
  if (stage == 'preparing') return '速度: —';
  // `progress == null` 是刚 begin、首帧还没上报：与第一行的「剩余文件: 统计中」
  // 保持同一口径，别写成"还不知道"的「—」。
  if (progress == null) return '速度: 统计中';
  final windDown = _isWindDownStage(stage);
  // 清理阶段没有字节流动，但用户要看到真实速度：用冻结值，绝不改成文案。
  // 非收尾阶段不读冻结值，避免运行中偶尔一帧没样本时把旧速度当当前速度。
  if (!windDown && progress.isCollectingStats) return '速度: 统计中';
  final speed = windDown
      ? progress.lastKnownBytesPerSecond ?? progress.bytesPerSecond
      : progress.bytesPerSecond;
  // 非有限值（NaN/Inf）等同于没有速度：写 `0B/s` 是伪造，`—` 才是真话。
  if (speed == null || !speed.isFinite || speed <= 0) return '速度: —';
  return '速度: ${_formatSpeedExact(speed)}';
}

/// 字节格式化：1024 进制、`>=100` 取整、否则 1 位小数（与 TwinTrack 列表口径一致）。
///
/// 「已处理 / 总量」行与 M4「剩余 / 总」行共用它，两行的小数位才不会打架。
String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = <String>['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var index = 0;
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024;
    index++;
  }
  final text =
      value >= 100 ? value.toStringAsFixed(0) : value.toStringAsFixed(1);
  return '$text ${units[index]}';
}

String _formatSpeed(double? speed) {
  // M1/M2/M3 的旧语义原样保留（P3 只要求 M4 不再出现这句话）。
  // M4 不走这里：它由 [_speedLine] 渲染「速度: 12.34M/s / — / 统计中」。
  // 「速度计算中」在 M4 运行路径上已不可达（showRemainingTotals 分支不引用本函数）。
  if (speed == null || speed <= 0) return '速度计算中';
  return '${_formatBytes(speed.round())}/s';
}

/// 面板速度，照 TwinTrack `core/format.dart:formatSpeed`（MT 2.26.4 口径）。
///
/// 1024 进制、固定 2 位小数、后缀 `B/K/M/G/T` + `/s`；不足 1024 时按整数输出
/// （`512B/s`），避免出现 `0.00B/s`。
///
/// 为什么 M4 单开一套而不是复用 [_formatSpeed]：TwinTrack 的「速度」行就是
/// `12.34M/s`，而 [_formatBytes] 在 >=100 时取整、<100 时 1 位小数，两者
/// 精度口径不同；合成一个函数会让两边任一界面失真。
String _formatSpeedExact(double bytesPerSecond) {
  final value =
      bytesPerSecond.isFinite && bytesPerSecond > 0 ? bytesPerSecond : 0.0;
  if (value < 1024) return '${value.toInt()}B/s';
  const units = <String>['K', 'M', 'G', 'T'];
  var scaled = value / 1024;
  var unit = 0;
  while (scaled >= 1024 && unit < units.length - 1) {
    scaled /= 1024;
    unit++;
  }
  return '${scaled.toStringAsFixed(2)}${units[unit]}/s';
}
