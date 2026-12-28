import 'package:flutter/material.dart';

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/circular_iot_toggle.dart';

/// 单行形态里版本徽章的**外框宽度上限**（含左右各 6dp 内边距）。
///
/// ## 为什么要有一个上限
///
/// 徽章在单行形态里是**固定宽度**（不 `Flexible`），好把剩余宽度全让给名字——
/// 曾经两个 `Flexible` 平分，`CCC追漫台` 明明放得下却被截成 `CCC追…`。但如果
/// 完全不给上限，一个畸形超长的版本号就会把整行顶爆。名字是主要信息、版本是
/// 可退让的次要信息，所以让徽章自己封顶并在内部省略。
///
/// ## 140 的依据（Roboto 11 号 + 左右各 6 内边距）
///
/// - 常规版本号 `1.0.0` / `1.1.6` / `1.13.0`：徽章约 37–43dp，远低于上限；
/// - 极端但合法的 `1.0.0-beta.12+build`：约 100dp，**完整放得下、不触发省略**；
/// - 要顶到 140 需要约 40 个字符的版本号，超出 semver 的实际用法，省略可接受。
///
/// ⚠️ 布局（名字+徽章那一行的 `ConstrainedBox`）与宽度判据（`badgeWidth` 取
/// `min(自然宽度, 本值)`）必须共用这一个常量，否则又会出现「判据说够、布局却截断」。
const double kSourceBadgeMaxWidth = 140;

/// 行尾开关**占位盒子**的边长（dp）。
///
/// 取 `CircularIotToggle` 的热区盒子：组件内部取 `max(hitTarget, size, 44)`，
/// 默认 `hitTarget = 48`，所以真实开关的外层盒子恒为 48×48。占位必须是同一个数，
/// 否则「行内开关」与「开关被取走的轻量行」在版本徽章、三按钮的位置上会差 48dp，
/// 两页就不可能"看起来一样"。
///
/// ⚠️ 改 [CircularIotToggle] 的默认 `hitTarget` 时必须同步这里，以及下面布局公式
/// 里的 `switchWidth`（三者本来就是同一个量的三个写法）。
const double kSourceSwitchSlotSide = 48;

/// 源入口行右侧的一个图标按钮（查看源文件 / 检查更新 / 删除源）。
///
/// ## 为什么不用裸 `IconButton`
///
/// 裸 `IconButton` 默认是 `padding(8)` + `constraints(minWidth/minHeight: 48)` +
/// `MaterialTapTargetSize.padded`（再往 48 撑一层），**每个按钮实际占 48dp**，
/// 三个就是 144dp——在手机的宽度预算里这是最大的一块，直接导致这一行装不下、
/// 被降级成两行（实测见 [SourceEntryHeaderRow] 类注释）。
///
/// ## 三件一起压，只压到 40 而不是更小
///
/// 1. `tapTargetSize: shrinkWrap`：不让 `padded` 再补一层到 48；
/// 2. `padding: EdgeInsets.zero` + `constraints(min 40)`：盒子就是 40dp；
/// 3. 图标 20dp：视觉大小跟着盒子走，否则图标仍占 24、盒子被顶回 40 以上。
/// 4. ⚠️ `visualDensity` 必须显式给 `standard` ——**踩过一次坑**：先前写成
///    `VisualDensity.compact`，它会把 `minWidth` 再缩 8dp（`IconButton` 内部对
///    constraints 调 `effectiveConstraints`），实际量到的按钮只有 32dp，既让间距
///    显得诡异，也让"一行需要多宽"的估算与渲染对不上。
///
/// 于是每个按钮 **40×40**，三个共 120dp（原 144dp，省下 24dp）。
///
/// ⚠️ 取舍：40 < Material 规范的 48。这里有意接受它——
/// - 这是列表行里的**次级操作**，主操作（展开/开关）不在这里；
/// - 「删除」有二次确认，误触不会立刻造成损失；
/// - 三个按钮相邻且图标语义差异大（编辑 / 刷新 / 垃圾桶），误点概率低；
/// - 如果按 48 保留，用户「争取一行显示完」的诉求在常见手机宽度上做不到。
///
/// 反过来，**不要学着把它压到 36 以下**：40 已经是"能一行放下"与"点得中"的交点，
/// 再小就真的会误点。
class SourceEntryActionButton extends StatelessWidget {
  const SourceEntryActionButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  /// 动作名。图标没有文字说明时是猜谜，桌面悬停 / 语音助手都靠它读出含义。
  final String tooltip;

  /// 图标。
  final IconData icon;

  /// 为 null 时禁用（页面忙碌，或调用方没给动作）。
  final VoidCallback? onPressed;

  /// 按钮盒子边长（dp）。见类注释的三件套推导。
  static const double side = 40;

  /// 图标边长（dp）。比 Material 默认的 24 小一档，盒子才能真的停在 40。
  static const double iconSize = 20;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: tooltip,
        icon: Icon(icon, size: iconSize),
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: side, minHeight: side),
        // ⚠️ 必须是 standard：compact 会把上面的 minWidth 再缩 8dp（实测只有 32dp）。
        visualDensity: VisualDensity.standard,
        style: IconButton.styleFrom(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      );
}

/// 分组小标题：「内置源」/「自定源（N）」。
///
/// 用浅色小字 + 上方留白，**不是** `ListTile`：它与源入口行里的「名字 + 版本徽章」
/// 必须一眼可分，否则用户会以为分组标题也是一个源。分组之间的主分割线由页面自己
/// 画（`SettingsSectionDivider`），这里不重复。
///
/// ## 右侧的排序按钮（108 计划，2026-12-11）
///
/// 「自定源」组的标题右侧挂一个 [SourceEntryActionButton]（`swap_vert` 图标），
/// 点进排序页。它复用源行动作按钮的 40dp 盒子，而不是裸 `IconButton`：
/// 裸 `IconButton` 默认 48dp 还会再加一层 `padded` 热区，把标题行撑高、也让
/// 「标题行」和「源行」的图标视觉尺寸不一致。
///
/// ⚠️ 按钮**只在「自定源」组给**（[onSort] 非 null）：内置源顺序是产品硬约束，
/// 不提供用户排序。没有按钮时标题行高度保持原样（42dp），有按钮时 52dp
/// ——两个页面都按这个高度估算分组行，改尺寸要两处一起改（见 `accounts_page.dart`
/// 的 `_kGroupHeaderExtent`）。
///
/// ⚠️ 这一组分组的文字**故意不走翻译表**：与它并列的「已启用，点击停用」「查看源
/// 文件」等条目同样是原文，加不加翻译要在文案口径上一次决定（见
/// `docs/架构/settings.md` 的已知边界），单加这一处会造成同一块界面中英混排。
class SourceSectionHeader extends StatelessWidget {
  const SourceSectionHeader(this.label, {super.key, this.count, this.onSort});

  final String label;

  /// 只在「自定源」上给：数量本身就是用户判断"我装了多少源"的信息。
  final int? count;

  /// 右侧排序按钮的回调；null = 不画按钮（内置源 / 其它调用方）。
  final VoidCallback? onSort;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final title = Text(
      count == null ? label : '$label（$count）',
      style: TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w600,
        color: colorScheme.onSurfaceVariant,
      ),
    );
    final sort = onSort;
    if (sort == null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
        child: title,
      );
    }
    // 有按钮时压缩上边距：文字中心落在 8 + 40/2 = 28dp，与无按钮形态的
    // 20 + 18/2 = 29dp 几乎重合，两种标题在视觉上仍是同一条基线。
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 4, 4),
      child: Row(
        children: [
          Expanded(child: title),
          SourceEntryActionButton(
            tooltip: '排序自定源',
            icon: Icons.swap_vert,
            onPressed: sort,
          ),
        ],
      ),
    );
  }
}

/// 自定源在**管理类页面**里的三个动作：编辑 / 更新 / 删除 / 启用开关。
///
/// ## 为什么是回调注入，而不是让组件自己去调 `JsSources.*`
///
/// 这几个动作背后牵着一串页面状态：「不再提示」的确认偏好（settings 224 槽）、
/// 页面的忙碌标志、SnackBar 通道、展开集合。如果把这套逻辑在账号页复制一份，
/// 两边必然各自漂移——同一个「删除源」在两页弹出不同的确认文案，是最典型的双份
/// 实现腐坏。所以真正的实现放在 [`components/source_actions.dart`] 的
/// `SourceActions` 里，两页各持一个实例、各传自己的一句话回调。
///
/// ## 某个回调为 null 时的语义
///
/// 对应按钮按禁用态**照常画出**（`onPressed: null`），不隐藏：隐藏会改变行宽，
/// "两页同一样式"的前提就没了。
class SourceEntryActions {
  const SourceEntryActions({
    required this.onToggleEnabled,
    required this.onEdit,
    required this.onUpdate,
    required this.onDelete,
  });

  /// 开关回调；为 null 时开关禁用（只读入口）。
  final ValueChanged<bool>? onToggleEnabled;

  /// 三个图标按钮的回调。
  final VoidCallback? onEdit;
  final VoidCallback? onUpdate;
  final VoidCallback? onDelete;
}

/// 一个源在列表里的**入口行**：真正画开关的那一版。
///
/// 「设置 → 漫画源」页用它；它自己持有开关并直接调 [SourceEntryActions.onToggleEnabled]。
/// 账号管理页用 [SourceEntryCompactHeaderRow]：布局与判据**完全共用**（同一个
/// [SourceHeaderLayoutMixin]），只把开关换成同尺寸占位，由账号页自己画进去。
///
/// 两种形态（单行 / 降级双行）与全部取舍见 `SourceHeaderSpec` 上方的说明。
class SourceEntryHeaderRow extends StatefulWidget {
  const SourceEntryHeaderRow({
    super.key,
    required this.source,
    required this.version,
    required this.enabled,
    required this.collapsible,
    required this.expanded,
    required this.busy,
    required this.onToggleExpanded,
    required this.actions,
  });

  /// 这个源。
  final ComicSource source;

  /// 版本文字（内置源是应用版本，自定源是安装索引里的源版本）。
  final String version;

  /// 当前是否启用。停用时整行降透明度。
  final bool enabled;

  /// 这个源的展开内容是不是可折叠的（= 是不是内置源，判据
  /// `ComicSource.builtIn.contains`）。
  ///
  /// false 时（自定源）：**不画展开箭头**、`leading` 留空、**点标题行不折叠**。
  /// ⚠️ 不要改成"传一个 no-op 回调"：那会画出"点了有用"的水波纹，而自定源的内容
  /// 本来就恒展开，点名字没有可切换的状态。
  final bool collapsible;

  /// 是否已展开（只影响箭头朝向）。
  final bool expanded;

  /// 页面级忙碌态：真时开关与三个按钮全部禁用。
  final bool busy;

  /// 点标题行切换展开（只有内置源会真的生效）。
  final VoidCallback onToggleExpanded;

  /// 开关与三按钮的动作。
  final SourceEntryActions actions;

  @override
  State<SourceEntryHeaderRow> createState() => _SourceEntryHeaderRowState();
}

class _SourceEntryHeaderRowState extends State<SourceEntryHeaderRow>
    with SourceHeaderLayoutMixin<SourceEntryHeaderRow> {
  @override
  SourceHeaderSpec get spec => SourceHeaderSpec(
        source: widget.source,
        version: widget.version,
        enabled: widget.enabled,
        collapsible: widget.collapsible,
        expanded: widget.expanded,
        onToggleExpanded: widget.onToggleExpanded,
        onEdit: widget.actions.onEdit,
        onUpdate: widget.actions.onUpdate,
        onDelete: widget.actions.onDelete,
        inlineSwitch: _switch(
          onChanged: widget.busy ? null : widget.actions.onToggleEnabled,
        ),
      );

  Widget _switch({required ValueChanged<bool>? onChanged}) => CircularIotToggle(
        value: widget.enabled,
        // 尺寸取 `compactSmall`（36 视觉）：44 档在手机宽度下依然挤成两行。
        // 视觉变小**不影响可点性**：组件内部取 `max(hitTarget, size, 44)`，
        // 默认热区 48，量到的外层盒子仍是 48×48。
        size: CircularIotToggleSize.compactSmall,
        // 状态语义交给组件自身（它报 toggled / enabled）；不再额外朗读源名——
        // 整行的语义节点已经把名字读出来了。
        onChanged: onChanged,
      );
}

/// 账号管理页用的**轻量入口行**：布局与 [SourceEntryHeaderRow] 逐像素相同，但
/// 行尾那个开关改由调用方提供（[switchBuilder]）。
///
/// ## 为什么账号页要把开关交出去
///
/// 账号页里开关的勾选值、忙碌态、回调与「登录 / 站点 / 资料」联动，都住在
/// `accounts_page.dart` 的自定源块 State 里，并且这几样每帧都参与该块的 `setState`。
/// 让本组件再持有一次，就得在两处之间同步一个可能晚一帧的值（表现为开关闪一下
/// 旧状态）。
///
/// 交出去之后布局判据仍然只有一份：本组件与 [SourceEntryHeaderRow] 共用同一个
/// [SourceHeaderLayoutMixin]（测量、单行/双行分流、两套排布），开关只是被
/// [switchBuilder] 换成了调用方的那一个——尺寸约定见下。
///
/// ## [switchBuilder] 的尺寸约定（必须遵守，否则"两页一样"就不成立）
///
/// 返回的开关必须是 [kSourceSwitchSlotSide]（48dp）见方的热区盒子：
/// `CircularIotToggle` 的默认 `hitTarget = 48` 正好满足，**不要再包 Flexible、
/// 不要再改 hitTarget**。判断"一行放不放得下"的公式里，开关那一段就按 48 算。
class SourceEntryCompactHeaderRow extends StatefulWidget {
  const SourceEntryCompactHeaderRow({
    super.key,
    required this.source,
    required this.version,
    required this.enabled,
    required this.collapsible,
    required this.expanded,
    required this.busy,
    required this.onToggleExpanded,
    this.actions = const SourceEntryActions(
      onToggleEnabled: null,
      onEdit: null,
      onUpdate: null,
      onDelete: null,
    ),
    this.switchBuilder,
  });

  final ComicSource source;
  final String version;
  final bool enabled;
  final bool collapsible;
  final bool expanded;
  final bool busy;
  final VoidCallback onToggleExpanded;

  /// 三按钮动作。开关不在这里——见 [switchBuilder]。
  final SourceEntryActions actions;

  /// 行尾开关的构建器（约定见类注释）。
  ///
  /// 为 null 时预留一个同尺寸的空位（只读入口 / 测试）。
  final WidgetBuilder? switchBuilder;

  @override
  State<SourceEntryCompactHeaderRow> createState() =>
      _SourceEntryCompactHeaderRowState();
}

class _SourceEntryCompactHeaderRowState
    extends State<SourceEntryCompactHeaderRow>
    with SourceHeaderLayoutMixin<SourceEntryCompactHeaderRow> {
  @override
  SourceHeaderSpec get spec => SourceHeaderSpec(
        source: widget.source,
        version: widget.version,
        enabled: widget.enabled,
        collapsible: widget.collapsible,
        expanded: widget.expanded,
        onToggleExpanded: widget.onToggleExpanded,
        onEdit: widget.actions.onEdit,
        onUpdate: widget.actions.onUpdate,
        onDelete: widget.actions.onDelete,
        inlineSwitch: widget.switchBuilder?.call(context),
      );
}

/// 轻量入口行在 [SourceEntryCompactHeaderRow.switchBuilder] 为 null 时预留的
/// 「开关占位」Key：测试用它确认"没有开关时位置仍然被占住"。
Key switchSlotKeyOf(String sourceKey) =>
    ValueKey<String>('source-entry-switch-slot-$sourceKey');
/// 把两套入口行的字段对齐成一份，供 [SourceHeaderLayoutMixin] 共用。
class SourceHeaderSpec {
  const SourceHeaderSpec({
    required this.source,
    required this.version,
    required this.enabled,
    required this.collapsible,
    required this.expanded,
    required this.onToggleExpanded,
    required this.onEdit,
    required this.onUpdate,
    required this.onDelete,
    this.inlineSwitch,
    this.switchSlotKey,
  });

  final ComicSource source;
  final String version;
  final bool enabled;
  final bool collapsible;
  final bool expanded;
  final VoidCallback onToggleExpanded;
  final VoidCallback? onEdit;
  final VoidCallback? onUpdate;
  final VoidCallback? onDelete;

  /// 行内开关（可管理入口才有；**不含**外层 Tooltip）。
  final Widget? inlineSwitch;

  /// 开关占位 Key（轻量入口才有）。
  final Key? switchSlotKey;
}

/// 两套入口行共用的**布局实现**：测量、单行/双行分流、两套排布都只在这里写一次。
///
/// 为什么用 mixin 而不是抽象基类：两个行控件之间只有「开关从哪来」「按钮回调从哪来」
/// 两处不同，`build` 各写一行、其余全部共享——任何一处改动都不可能只改到一页，
/// 这正是「账号页套用漫画源页全部样式」能被测试一把守住的基础。
///
/// ## 单行 / 双行：**先尝试一行，实测塞不下才降级双行**
///
/// 单行（目标形态，绝大多数源）：
///
/// ```text
/// 内置源   [▶] [名字] [版本徽章]                    [开关]
/// 自定源       [名字] [版本徽章]              [开关]  [✎][↻][🗑]
///    ↑ 只有内置源有箭头，自定源没有这一格、内容也恒展开
/// ```
///
/// 降级双行（兜底：「只是在我们刚刚那个调整后还塞不下的情况才这样以窄屏显示」）：
///
/// ```text
/// 自定源       [名字]                              [开关]
///              [版本徽章]                      [✎][↻][🗑]
/// ```
///
/// 判据不是固定屏宽阈值，而是**按每个源实测**：用 `TextPainter` 按当前
/// `TextStyle` + `textScaler` 量出名字与徽章的宽度，加上固定开销，与
/// `constraints.maxWidth` 比较。短名字（「カドコミ」）在 360dp 就能单行，长名字
/// （「一个名字比较长的自定源哦」）到 411dp 仍会降级——**同一个列表里行高不一致是
/// 有意的**，用户已明确接受。
///
/// ## 开关的语义
///
/// `CircularIotToggle`（iOS 视觉的圆形开关，见 `components/circular_iot_toggle.dart`）
/// 用「外环 + 内环 / 竖条」的形态直接表达 I/O 语义。尺寸取 `compactSmall`（36dp
/// 视觉），热区仍由组件兜到 48dp。**不配「已启用」文字**（2026-12-09 用户定）：状态
/// 由组件自身的 `Semantics(toggled)` 与外层 `Tooltip`（「已启用，点击停用」/
/// 「已停用，点击启用」）承担。开关与按钮之间只留 6dp 纯视觉间距。
///
/// ## 为什么内置源不画三个按钮（2026-12-09 用户要求）
///
/// 内置源的代码在应用内，没有"安装文件"可操作：编辑只会弹一段说明、更新没有更新
/// 地址、删除提示安装信息缺失。三个按钮对内置源**只有噪声**——用户对比 venera 后
/// 明确说「内置源就不必这些了」。开关继续保留：内置源仍要能启用 / 停用。
///
/// ⚠️ 旧决策曾是「三个按钮对内置源保留位置但都没有实际动作，固定按钮位置是为了不让
/// 某个源少按钮导致误点」。本次按用户要求推翻它：三按钮本来就只出现在自定源上，
/// 行与行之间不会出现"同一位置的按钮含义不同"，误点风险反而更低。
///
/// ## 整行可点，但按钮不被"展开"抢走
///
/// `ListTile.onTap` 覆盖整行，图标按钮在 `trailing` 里各自吃掉自己的点击——手写
/// 标题行（而不是 `ExpansionTile`）就是为了这一点：`ExpansionTile` 的点击区域与
/// trailing 的关系是它自己定的，塞多个可交互控件进去必然有一个抢不到。
mixin SourceHeaderLayoutMixin<T extends StatefulWidget> on State<T> {
  /// 两套控件把字段对齐后的规格。子类**只**实现这一个 getter，其余全部共享。
  SourceHeaderSpec get spec;

  @override
  Widget build(BuildContext context) => buildSourceHeader(context, spec);

  /// 构建整行。
  ///
  /// 抽成方法而不是直接把代码写进 `build`：两个子类的 `build` 各自只有一行（见
  /// `build` 的覆盖），真正共用的全部内容在这里，调用点一眼能看出"两页用的是同一份
  /// 实现"。
  Widget buildSourceHeader(BuildContext context, SourceHeaderSpec spec) {
    final colorScheme = Theme.of(context).colorScheme;
    // 停用的源整行降低不透明度：一行灰色比在名字后面加「已停用」四个字更省位置，
    // 也能让用户在长列表里一眼扫出哪几个没在用。
    final dimmed = !spec.enabled;
    final sourceName = spec.source.name;

    /// 版本徽章（自带内边距与圆角）。单行形态排在名字右侧；降级双行时排在第二行左侧。
    ///
    /// 字号 11 是**下限**：再小在 2×/3× 高密度屏上会发虚。用户要的是"小一点"，
    /// 11 号 + 6/1 内边距 + 6 圆角已经把徽章从 62dp 收到约 50dp。
    final badge = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        spec.version,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 11, color: colorScheme.onSurface),
      ),
    );

    final nameText = Text(
      sourceName,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontWeight: FontWeight.w600,
        color: dimmed ? colorScheme.outline : null,
      ),
    );

    /// 名字 + 版本徽章挤在同一行（**宽屏**的 title 形态）。
    ///
    /// 名字用 `Flexible` 吃掉徽章之外的全部剩余宽度，徽章按**自己的自然宽度**排
    /// （`Container` 里只有一行文本，自然宽度就是文本宽度 + 12 内边距），并受
    /// [kSourceBadgeMaxWidth] 封顶。
    ///
    /// ⚠️ 不要把徽章也套上 `Flexible`（2026-12-10 修过一次正这种写法）：两个
    /// `Flexible` 会**平分**剩余宽度，名字只拿到一半，`CCC追漫台` 明明够宽却被截成
    /// `CCC追…`，而且判据按完整名字宽度估算，还说"够、走单行"——判据与布局自相矛盾。
    Widget nameAndBadgeRow() => Row(
          children: [
            Flexible(child: nameText),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: kSourceBadgeMaxWidth),
              child: badge,
            ),
          ],
        );

    /// 行内开关（或账号页的同尺寸占位）。
    ///
    /// 占位之所以是 48×48 的空盒子而不是 `SizedBox.shrink()`：形状与真实开关的
    /// 热区盒子逐字相同，版本徽章与三按钮的坐标才不会差出 48dp——「两页看起来一样」
    /// 由几何保证，而不是靠肉眼对。
    Widget switchCluster() {
      final inline = spec.inlineSwitch;
      if (inline != null) {
        // 外层 Tooltip 兜住两种来源的开关：可管理入口的 `CircularIotToggle` 没有
        // 自己的 Tooltip，账号页那个也一层不叠（叠了长按会弹两层提示）。
        return Tooltip(
          message: spec.enabled ? '已启用，点击停用' : '已停用，点击启用',
          child: inline,
        );
      }
      return SizedBox.square(
        key: spec.switchSlotKey,
        dimension: kSourceSwitchSlotSide,
      );
    }

    /// 三个图标按钮（**只属于自定源**）。
    ///
    /// 内置源没有可操作的安装文件，画出来只是噪声——用户明确说「内置源就不必这些了」。
    /// 判据复用 `collapsible`（= 是不是内置源），**不另造一把尺子**。内置源调用方
    /// 得到的是空 `Row`（尺寸 0），排布不受影响。
    ///
    /// 忙碌时禁用（`busy` 是页面级状态，与开关同一个开关量）。
    Widget actionButtons() => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!spec.collapsible) ...[
              SourceEntryActionButton(
                tooltip: '查看源文件',
                icon: Icons.edit_note,
                onPressed: spec.onEdit,
              ),
              SourceEntryActionButton(
                tooltip: '检查更新',
                icon: Icons.update,
                onPressed: spec.onUpdate,
              ),
              SourceEntryActionButton(
                tooltip: '删除源',
                icon: Icons.delete_outline,
                onPressed: spec.onDelete,
              ),
            ],
          ],
        );

    /// 单行时跟在名字后面的一整组：开关 +（自定源的）三按钮。
    Widget wideControls() => Row(
          mainAxisSize: MainAxisSize.min,
          children: [switchCluster(), const SizedBox(width: 6), actionButtons()],
        );

    /// 降级形态的第一行（`ListTile.title` 位置）。
    ///
    /// - **自定源**（`collapsible == false`）：名字 … 开关。徽章与三按钮去第二行。
    /// - **内置源**（`collapsible == true`）：名字 + 徽章 … 开关。内置源没有三个
    ///   按钮，第二行只剩一个徽章会很怪；它又比自定源少 120dp 的按钮开销。
    ///
    /// ⚠️ `collapsible` 的正负语义与直觉相反：它表示「**可折叠** = **内置源**」。
    Widget stackedTitle() {
      if (spec.collapsible) {
        // 内置源：名字 + 徽章，开关在右端。
        //
        // ⚠️ 这里名字与徽章也是**平分**剩余宽度的两个 `Flexible`——但不改成
        // 「名字 Flexible + 徽章固定」：内置源有 leading 箭头，一行可用宽度本来就
        // 更少，走降级这条路的都是"确实塞不下"的极端屏（320dp + 2× 字号）。此时
        // 尾部还有开关要吃空间，让名字和徽章按比例一起退让，比让名字吃掉全部再把
        // 超长的徽章截一半更不容易溢出。降级形态本来就是兜底，不追求名字完整。
        return Row(
          children: [
            Flexible(child: nameText),
            const SizedBox(width: 6),
            Flexible(child: badge),
            const SizedBox(width: 8),
            switchCluster(),
          ],
        );
      }
      // 自定源：名字 + 开关（徽章与三按钮去第二行）。
      //
      // 开关是 `Flexible` 里唯一的孩子，所以它拿到的是"扣掉名字自然宽度之后"的
      // 空间（`CircularIotToggle` 有固定的 48 方框）。名字这边不存在"平分"问题：
      // 一旦名字需要超过剩余宽度，`requiredWidth` 判据早就把这个源判成降级形态，
      // 不会走到这里。保留 `Flexible` 只为不溢出（大字号临界点上退化成省略号）。
      return Row(
        children: [
          Flexible(child: nameText),
          const SizedBox(width: 8),
          Flexible(child: switchCluster()),
        ],
      );
    }

    /// 降级形态的第二行（`ListTile.subtitle` 位置）：徽章在左，三个按钮在右。
    ///
    /// 用的就是用户配图里的排布：`[版本徽章] ────── [✎][↻][🗑]`。
    /// ⚠️ 内置源没有三按钮，不会走到这里（见 [stackedTitle]）。
    Widget stackedBottomRow() => Row(
          children: [
            // 徽章可以被压缩（版本号特别长时省略），但 `Flexible` 只包它一个，
            // 保证按钮永远排在可见的右端。
            Flexible(child: Align(alignment: Alignment.centerLeft, child: badge)),
            const Spacer(),
            actionButtons(),
          ],
        );

    return LayoutBuilder(builder: (context, constraints) {
      // ── 单行还是双行：按**实测宽度**判断，不用固定阈值 ──────────────────
      //
      // 为什么不设死阈值（`width < 420` 之类）：一行的实际需求跟**源名的长度**
      // 强相关——「包子漫画」比「カドコミ」宽一倍多，同一个屏宽下前者可能已经放
      // 不下、后者还有富余。任何固定阈值都必然在某些源上判错。
      //
      // ⚠️ **这个名字宽度必须是标题实际能拿到的宽度**，不能是别的值：判据说"够"、
      // 布局却把名字截了，就等于没判。
      //
      // 名字与徽章用 `TextPainter` 按**当前真实 TextStyle 与 textScaler** 量：
      // 大字号下文字会跟着放大，量出来的宽度也一起变，判据不会失准。31 个源各量
      // 两次是纯计算（没有 IO、不建引擎），成本可以忽略。
      final textScaler = MediaQuery.textScalerOf(context);
      final titleStyle = DefaultTextStyle.of(context).style.merge(
            TextTheme.of(context).bodyLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: dimmed ? colorScheme.outline : null,
                ),
          );
      final textDirection = Directionality.of(context);

      double measure(String text, TextStyle style) => (TextPainter(
            text: TextSpan(text: text, style: style),
            textDirection: textDirection,
            textScaler: textScaler,
            maxLines: 1,
          )..layout())
              .width;

      // 版本徽章：文本宽 + 左右 6 内边距（见上面 `badge` 的 padding），再按布局里
      // 的外框上限封顶——`min` 而不是直接用自然宽度，否则超长版本号会让公式高估、
      // 把本该单行的源误判成双行。
      final rawBadgeWidth = measure(
            spec.version,
            TextTheme.of(context).bodyLarge!
                .copyWith(fontSize: 11, color: colorScheme.onSurface),
          ) +
          12;
      final badgeWidth = rawBadgeWidth > kSourceBadgeMaxWidth
          ? kSourceBadgeMaxWidth
          : rawBadgeWidth;
      final nameWidth = measure(sourceName, titleStyle);

      // ── 两侧固定开销 ────────────────────────────────────────────────────
      //
      // 这些常数是**按实际渲染反推**的，不是照 `_LisTileDefaultsM3` 抄的：
      // 宽 520dp 的单行渲染里量到
      //   名字.left=16 / 徽章.left=90（名字宽 66 → 间隔 8）/ 徽章.right=159.5
      //   开关.left=310.5（徽章与 trailing 之间 16 由 `horizontalTitleGap` 给出）
      //   三个按钮.left=400/440/480、right=520（按钮各 40，恰好顶到行右缘，
      //   M3 的 contentPadding 右内边距 24 在 trailing 非空时并不额外生效）
      // 逐一相减后确定下面这几项。
      const double leftPadding = 16;
      const double rightPadding = 0;
      // 有 leading（只有内置源有箭头）时：箭头 24 + minLeadingWidth 40 + gap 16。
      const double leadingCost = 24 + 40 + 16;
      // 名字与徽章之间的间隔（`nameAndBadgeRow` 的 SizedBox），以及徽章与 trailing
      // 之间的 `horizontalTitleGap`（默认 16）。
      const double nameBadgeGap = 8;
      const double titleTrailingGap = 16;
      // 开关 = 组件的方盒子，取 `max(hitTarget, size, 44)` = max(48, 36, 44) = 48。
      // 「已启用 / 已停用」文字已经按用户要求删掉，这里不再算它的宽度。
      const double switchWidth = kSourceSwitchSlotSide;
      // 开关与按钮之间的纯视觉间距（`wideControls` 的 SizedBox）。
      const double switchActionsGap = 6;
      // 三按钮每个 40 宽（[SourceEntryActionButton.side]，固定 constraints），
      // 只有自定源才有。
      final actionsWidth =
          spec.collapsible ? 0.0 : SourceEntryActionButton.side * 3;

      // 余量：中文与日文在判据边界上容易差几个像素（字形宽度取整、`Flexible` 的
      // 分配略有出入）。留 4dp，避免"量出来刚好相等、实际溢出 1px"的临界抖动。
      const double safetyMargin = 4;

      // 从行左缘到「名字可以开始画」的偏移，以及从名字结束到行右缘的固定开销
      // （徽章 + 两种 gap + trailing + 余量）。拆开命名有两个理由：
      // 1. 让下面那条一致性断言能写成一句人话：名字实际能拿到的宽度必须 ≥ 量出来的
      //    名字宽度——判据和布局说的是同一个数；
      // 2. 只有 `nameBadgeGap + badgeWidth` 这一段（`nameAndBadgeRow` 里的内容）会
      //    被 `ListTile` 尾部空余退宽，其余部分不会（见断言处的说明）。
      final double titleStart =
          leftPadding + (spec.collapsible ? leadingCost : 0);
      const double reservedAfterName = titleTrailingGap +
          switchWidth +
          switchActionsGap +
          rightPadding +
          safetyMargin;
      // 名字与徽章这一小组的实际宽度：`ListTile` 给标题的宽度必须不小于它，否则
      // `nameAndBadgeRow` 里的 `Flexible` 会把名字挤到省略号。
      final double titleContentWidth = nameBadgeGap + badgeWidth;

      // `requiredWidth` 的语义 = 名字能**完整**显示所需的最小行宽：左偏移 +
      // 名字 + 名字右侧的名字/徽章小组 + 更右的按钮与余量。
      final requiredWidth = titleStart +
          nameWidth +
          titleContentWidth +
          actionsWidth +
          reservedAfterName;

      final stacked = requiredWidth > constraints.maxWidth;

      // 判据与布局的**一致性护栏**（仅 debug）：判成单行，就意味着 `ListTile` 会把
      // 标题排在多宽里，而名字必须完整放得下。
      //
      // ⚠️ 不能简单写成 `titleWidth >= nameWidth`：`ListTile` 在 `trailing` 非空时
      // 的 `textConstraints` 用的是 `max(trailingSize.width + horizontalTitleGap, 32)`
      // ——只要 trailing 比 16 宽，多出来的部分（这里恰好 = `switchActionsGap` 6）
      // 就会**退还给标题**。右边所以是 `titleTrailingGap - switchActionsGap` 而不是
      // 16。一旦哪天 ListTile 的算法或这里的常数变了，这条断言会在 debug 下立刻
      // 报出来，而不是变成"名字悄悄被截"的线上问题（2026-12-10 就是这么查出来的）。
      assert(() {
        if (stacked) return true;
        final double titleWidth =
            constraints.maxWidth - titleStart - (titleTrailingGap - switchActionsGap);
        if (titleWidth >= nameWidth) return true;
        throw FlutterError.fromParts(<DiagnosticsNode>[
          ErrorSummary('源入口行判成单行，但名字放不下（判据与布局不一致）'),
          ErrorDescription('源名「$sourceName」需要 $nameWidth，标题只有 $titleWidth。'),
        ]);
      }());
      return ListTile(
        // 可折叠 = 点整行切换；不可折叠（自定源）不挂 onTap，点标题行没有反应。
        // onTap 为 null 时 ListTile 会把整行画成 disabled 态，这在这里是**期望**
        // 的：它准确表达了"这一行不再是一个可展开的开关"。开关与三个图标按钮是
        // 各自的 `InkWell` / `IconButton`，不受整行 disabled 影响，仍可正常点。
        onTap: spec.collapsible ? spec.onToggleExpanded : null,
        // 箭头只在可折叠时画。自定源连缩进一起不要（`leading: null` 而不是留一个
        // `SizedBox`）：留着空位会让没有箭头的行看起来"缺了一块"，而且用户要的
        // 就是这一块不再出现；两组的名字左边缘相差一个图标位，反而让"内置源可折叠、
        // 自定源是平铺列表"这件事在视觉上一眼可分。
        leading: spec.collapsible
            ? AnimatedRotation(
                // 展开指示：不用 ExpansionTile 自带的小箭头，统一用 chevron 跟着
                // 状态转。
                turns: spec.expanded ? 0.25 : 0,
                duration: const Duration(milliseconds: 150),
                child: Icon(
                  Icons.chevron_right,
                  color: dimmed ? colorScheme.outline : null,
                ),
              )
            : null,
        // ── 两种形态 ────────────────────────────────────────────────────────
        //
        // **单行**（塞得下时，紧凑化的目标）：
        //   自定源：名字 徽章 ────── 开关 [✎][↻][🗑]
        //   内置源：▶ 名字 徽章 ────────────── 开关
        // **双行**（兜底；只有自定源会真的双行）：
        //   第一行：名字 ───────────── 开关
        //   第二行：徽章 ──────────── [✎][↻][🗑]
        title: stacked ? stackedTitle() : nameAndBadgeRow(),
        // 单行：开关 + 三按钮都在 trailing 行尾；降级：开关跟着名字在第一行，
        // 第二行由 `stackedBottomRow` 画在 subtitle 里。
        //
        // ⚠️ 降级时**必须传 null 而不是不传**：`ListTile` 内部用 `trailing == null`
        // 决定是否给尾部留出 `horizontalTitleGap`，一个 `null` 表达式与"没传"等价，
        // 但写成显式三元让"这里确实没有 trailing"成为可读的意图。
        trailing: stacked ? null : wideControls(),
        subtitle: stacked && !spec.collapsible ? stackedBottomRow() : null,
        // 只有真的双行（自定源降级）才需要 `isThreeLine` 的更高行高。
        isThreeLine: stacked && !spec.collapsible,
      );
    });
  }
}
