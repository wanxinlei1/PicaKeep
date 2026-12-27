// 「打开一条收藏/历史条目时，先试哪个源」的候选链构造。
//
// ## 为什么需要单独的模块
//
// 收藏页（`pages/favorites/local_favorites.dart`）与历史页（`pages/history_open.dart`）
// 是两条独立的打开链路，但产品语义完全一致：
// - 本地下载命中 → 直接开本地（不进入候选链）；
// - 否则同一站点可能有**内置实现**与 **JS 源实现**两种，任一种不可用时用另一种
//   兜底（**双向降级**）；
// - 两边都不可用时，把所有原因合并给用户；
// - 「先试内置还是先试 JS」由同一个设置（`sourceOpenPrioritySettingIndex`）决定。
//
// 如果两处各写一份，必然分叉（历史侧曾经就写死「hitomi 本版本没有该来源」而
// 收藏侧能降级）。所以候选构造只在这里做**纯计算**：不读设置、不碰 IO，设置由
// 调用方以字符串数组形式传入，便于单测直接构造。
//
// ## 为什么 type 必须带 domain
//
// 收藏与历史的枚举值**编号不同**（收藏 8=komiic / 历史 8=pixiv；收藏 6=nhentai /
// 历史 6=other），同一个 int 在两侧含义完全不同。因此所有 `ComicSourceTypeRegistry`
// 调用都必须显式传 [SourceTypeDomain]；本模块的入参就叫 `domain`，不给默认值，
// 防止调用方忘了传而串域。
//
// ## 内置实现的边界（重要）
//
// 本仓内置实现只有 `ComicSource.builtIn` 的 6 个
// （picacg / ehentai / jm / nhentai / pixiv / komiic）。收藏侧的
// `hitomi`（3）/ `htManga`（4）/ `copyManga`（7）与历史侧的
// `hitomi`（3）/ `htmanga`（4）只是**遗留 type 枚举**，没有打开实现——
// 遇到它们时只生成「同站点 JS 源」候选，绝不虚构一个内置候选。
//
// 站点归一**不建别名表**：只剥 `custom_` / `custom_js_` 前缀 + 统一小写。
// `copy_manga` 与 JS 源同名（注册表 legacy 表已吃掉历史拼写差异）；`Komiic` 的
// 大小写差异由小写归一解决。见 [siteKeyOfSourceKey]。
//
// ⚠️ 小写归一**只用于站点配对**。哈希判据（「这个落库 type 是不是这个源产生的」）
// 必须用**原始大小写**的裸 key（[bareSourceKeyOfSourceKey]）：源作者写
// `ManHuaGui` 就落 `ManHuaGui` 的哈希，拿小写算永远不相等。两种口径混用曾导致
// 大写 key 的 JS 源收藏/历史误报「JS 源未安装」。
library;

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';

/// 候选实现属于哪一类源；失败文案与「去哪个设置开关」的指引按它区分。
enum SourceOpenCandidateKind { builtIn, js, declarative }

/// 一条可尝试的打开候选。
///
/// [unavailableReason] 非空表示「现在不可用」，原因可直接展示给用户；这类候选
/// 不会被尝试，但会参与「全部失败」的原因合并——用户需要知道为什么每条路都
/// 走不通，而不是只看到最后一条。
class SourceOpenCandidate {
  const SourceOpenCandidate({
    required this.siteKey,
    required this.sourceKey,
    required this.kind,
    required this.displayName,
    this.unavailableReason,
    this.r18Blocked = false,
  });

  /// 归一后的站点标识（剥前缀 + 小写）。**只有相同站点才允许互相降级**。
  final String siteKey;

  /// 实际源 key：内置源如 `jm`，JS/声明式源如 `custom_js_jm` / `custom_xxx`。
  /// 「未安装」的说明性候选为空串（它不会被尝试）。
  final String sourceKey;

  final SourceOpenCandidateKind kind;

  /// 给界面/提示用的名字：内置源用源自身名（禁漫 / E-Hentai），
  /// 自定义源用源声明名。
  final String displayName;

  /// null = 可以尝试；非 null = 不可用原因（可直接展示）。
  final String? unavailableReason;

  /// 该内置候选是被 R18 可见性开关隐藏的（区别于「手动停用」）。
  ///
  /// 单独保留布尔而不是让调用方嗅探文案：产品要求「R18 降级成功后仍要提示」，
  /// 这条规则不能依赖中文措辞。只对内置候选有意义。
  final bool r18Blocked;

  bool get isAvailable => unavailableReason == null;

  bool get isBuiltIn => kind == SourceOpenCandidateKind.builtIn;

  /// 文案里的源标签：`内置源「禁漫」` / `JS 源「wnacg」` / `自定源「…」`。
  String get label => switch (kind) {
        SourceOpenCandidateKind.builtIn => '内置源「$displayName」',
        SourceOpenCandidateKind.js => 'JS 源「$displayName」',
        SourceOpenCandidateKind.declarative => '自定源「$displayName」',
      };
}

/// 裸源 key：剥掉 `custom_` / `custom_js_` 前缀，**保留源声明时的大小写**。
///
/// 这是**哈希判据**的取值口径：落库 type 是
/// `'custom_<源作者写的key>'.hashCode`，源作者写 `ManHuaGui` 就落
/// `ManHuaGui` 的哈希；小写化会让它与落库值永不相等。需要「是否同一站点」
/// 判断时再用 [siteKeyOfSourceKey] 小写归一。
///
/// ⚠️ 必须先剥 `custom_js_` 再交给 `normalizeSourceKey`：后者只按
/// `custom_` → `custom_js_` 的顺序各剥一次，对 `custom_js_jm` 会先剥成
/// `js_jm` 就不再看第二个前缀（见该方法的实现）。这里用
/// [jsKeyOfSourceKey] 先把 JS 前缀拿掉，语义才是「裸源 key」。
String bareSourceKeyOfSourceKey(String sourceKey) {
  final jsKey = jsKeyOfSourceKey(sourceKey) ?? sourceKey;
  return ComicSourceTypeRegistry.normalizeSourceKey(jsKey);
}

/// 站点标识：在 [bareSourceKeyOfSourceKey] 基础上**统一小写**。
///
/// 只用于「是否同一站点 / 能否互相降级」的配对，**绝不能拿去算哈希**（哈希必须
/// 保留原始大小写，见 [bareSourceKeyOfSourceKey] 与 `_sourceDeclaresType`）。
///
/// 必须统一小写，不能裸比较：
/// - 收藏侧历史别名 `sourceKeyOf(favorite, 8)` 返回大写 `'Komiic'`，而 JS 源
///   安装 key 归一后是小写 `komiic`；裸比较会让「Komiic 收藏 → 内置 komiic」
///   永远匹配不上；
/// - JS 源 key 由源作者决定大小写（`Komiic` / `komiic` 都存在），内置源 key
///   全是小写。
String siteKeyOfSourceKey(String sourceKey) =>
    bareSourceKeyOfSourceKey(sourceKey).toLowerCase();

/// 按优先度返回候选链（含不可用候选，带原因）。
///
/// [domain] 决定 `typeValue` 的解释口径；[sources] 是当前注册的全部源
/// （生产传 `ComicSource.sources`，测试可传假源）；[settings] 用于读优先度与
/// R18 可见性（生产传 `appdata.settings`）。
///
/// [anchorSourceKey] 非空时表示调用方**已经知道站点**（如本地详情页从
/// `DownloadedItem` 的 `sourceKey` / `DownloadType` 直接得到），此时只按它
/// 推导站点锚点，[domain] / [typeValue] 不参与解释；也不再做自定义 hash type
/// 的 `_sourceDeclaresType` 消歧（那个判据只用于「只有落库 hash、不知道站点」
/// 的旧条目）。本地详情页用这个模式把「已下载条目的在线详情」接进同一条
/// 候选链（89 §14.19）。
///
/// 顺序：优先度决定内置候选在自定义候选之前还是之后；同一侧内部保持 [sources]
/// 的注册顺序，不猜「用户想要哪个」。
///
/// 返回空列表表示「这条记录没有任何站点信息」——调用方退回各自的改造前文案。
List<SourceOpenCandidate> buildSourceOpenCandidates({
  required SourceTypeDomain domain,
  required int typeValue,
  required Iterable<ComicSource> sources,
  required List<String> settings,
  String? anchorSourceKey,
}) {
  final anchorRaw = anchorSourceKey?.trim() ?? '';
  final useAnchor = anchorRaw.isNotEmpty;
  final builtInKey = useAnchor
      ? null
      : ComicSourceTypeRegistry.builtinSourceKeyOf(domain, typeValue);
  final declaredKey =
      useAnchor ? null : ComicSourceTypeRegistry.sourceKeyOf(domain, typeValue);

  final anchors = <String>{
    if (useAnchor) siteKeyOfSourceKey(anchorRaw),
    if (builtInKey != null) siteKeyOfSourceKey(builtInKey),
    if (declaredKey != null) siteKeyOfSourceKey(declaredKey),
  }..removeWhere((key) => key.isEmpty);
  // 旧入口曾把「内置源」的 type 写成 `'pixiv'.hashCode` / `'jm'.hashCode`
  // （见 `tools/history_cover.dart` 的 `comicSourceForHistory` 反查分支）。
  // 这类 type 既不在内置枚举表里，也不在历史别名表里，两级反查都会落空；
  // 不兜底会让这些历史行从「能打开」退化成「找不到来源」。
  if (!useAnchor && anchors.isEmpty) {
    for (final builtIn in ComicSource.builtIn) {
      if (builtIn.key.hashCode == typeValue) {
        anchors.add(siteKeyOfSourceKey(builtIn.key));
        break;
      }
    }
  }

  final customCandidates = <SourceOpenCandidate>[];
  if (anchors.isNotEmpty) {
    for (final source in sources) {
      if (!source.key.startsWith('custom_')) continue;
      if (!anchors.contains(siteKeyOfSourceKey(source.key))) continue;
      // 内置枚举 type 不可能等于任何 `custom_*` 的 hashCode，此时无需消歧；
      // 自定义 hash type 才要比对落库形态，挡住导入侧 hash 撞上已占用枚举值时
      // 写出的 `custom_<key>_2`（见 user_data_transfer_venera.dart 的
      // `_occupiedRepoTypeKeys`）——那种条目宁可提示，也不能打开别的源的作品。
      //
      // 显式站点锚点来自真实 `sourceKey`（不是 hash type），站点已确定，
      // 不做哈希消歧：否则「本地条目 sourceKey=nhentai + 同站点 JS 源」会被误挡。
      if (!useAnchor &&
          builtInKey == null &&
          !_sourceDeclaresType(source, typeValue)) {
        continue;
      }
      customCandidates.add(_customCandidateFor(source));
    }
  } else if (!useAnchor) {
    // 两级反查都拿不到站点信息时的兜底：退回改造前的「hash 形态逐源比对」。
    //
    // 典型场景：**声明式源**的收藏 type 是 `'custom_<key>'.hashCode`，而注册表
    // 的已装源反查只认 JS 源索引、持久化索引只覆盖导入时登记过的源。不兜底的话
    // 这类收藏会从「能打开」退化成「来源暂不支持在线打开」。
    for (final source in sources) {
      if (!source.key.startsWith('custom_')) continue;
      if (!_sourceDeclaresType(source, typeValue)) continue;
      anchors.add(siteKeyOfSourceKey(source.key));
      customCandidates.add(_customCandidateFor(source));
    }
    if (customCandidates.isEmpty) return const <SourceOpenCandidate>[];
  } else {
    // 显式锚点归一后为空（如 `custom_js_` 残片）：没有站点可配对，也绝不能
    // 走到下面的 `anchors.first`（那会抛 StateError）。返回空候选，调用方
    // 按「无站点信息」给文案。
    return const <SourceOpenCandidate>[];
  }

  final builtInCandidate = _builtInCandidateFor(anchors, settings);
  final jsFirst = sourceOpenPriorityFromSettings(settings) ==
      SourceOpenPriority.jsFirst;
  final candidates = <SourceOpenCandidate>[
    if (jsFirst) ...customCandidates,
    if (builtInCandidate != null) builtInCandidate,
    if (!jsFirst) ...customCandidates,
  ];

  // 该站点没有任何已注册的自定义源：补一条「未安装」说明。
  //
  // 它不是真候选（不会被尝试），只用于让「全部失败」的合并文案能解释
  // 「本来还有 JS 源这条路」——否则用户只看到「内置源 R18 未开」就不知道
  // 还有第二条路。已安装但停用的源算真候选（命中上面的 customCandidates），
  // 所以不会误报「未安装」。
  if (customCandidates.isEmpty) {
    // 显示名优先用反查到的源 key；两级都落空时（旧 hash type 兜底路径）用
    // 站点锚点本身——锚点已经是归一后的裸 key，信息量相同。
    final rawLabel = declaredKey ?? builtInKey ?? anchors.first;
    final label = ComicSourceTypeRegistry.normalizeSourceKey(rawLabel);
    final displayName = label.isEmpty ? anchors.first : label;
    candidates.add(SourceOpenCandidate(
      siteKey: anchors.first,
      sourceKey: '',
      kind: SourceOpenCandidateKind.js,
      displayName: displayName,
      unavailableReason: 'JS 源「$displayName」未安装',
    ));
  }
  return candidates;
}

/// R18 开关未打开、内置源被隐藏却由其它源（JS / 自定源）打开成功时的提示。
///
/// 收藏页 / 历史页 / 本地详情页三处共用同一句文案：必须写明开关在哪，否则
/// 用户只看到一个「降级」表象，不知道内容是否完整取决于那个开关。
String r18FallbackNotice(
  SourceOpenCandidate blocked,
  SourceOpenCandidate opened,
) =>
    'R18 开关未打开，内置源「${blocked.displayName}」不可用，'
    '已改用 ${opened.label}打开；'
    '到「设置 → 浏览」开启「R18（18+）内置源」';

/// 内置 NHentai 详情取数失败（典型：未登录 → Cloudflare challenge 403）、
/// 改用同站已登录 JS 源 nhentai 打开「在线详情」时的提示（124 §124.12）。
///
/// 用户 2026-12-26 真机：内置 NH 未登录，`nhentai.net/g/<id>/` 被 CF challenge
/// 403；同一时间已登录的 JS 源 nhentai 的 API 200。这不是 R18 可见性问题，
/// 不能套用 [r18FallbackNotice] 把用户引去开 R18 开关——要处理的是内置
/// Nhentai 的登录态 / 站点验证（或保持用 JS 源）。
String nhentaiBuiltInFallbackNotice(
  SourceOpenCandidate blocked,
  SourceOpenCandidate opened,
) =>
    '内置源「${blocked.displayName}」当前不可用'
    '（未登录或被 Cloudflare 站点验证拦截），'
    '已改用 ${opened.label}打开';

/// 内置候选；站点在 [ComicSource.builtIn] 里没有实现时返回 null。
///
/// 判定「有实现」必须以**已注册的 6 个内置实例**为准（[ComicSource.builtIn]），
/// 而不是 type 枚举：`hitomi` / `htManga` / `copyManga` 有枚举值但没有实现，
/// 绝不凭空造内置候选。这里不查 `ComicSource.sources`：内置实例是固定集合，
/// 用 `sources` 反而会让「测试里清空了注册表」被误判成「没有内置实现」。
SourceOpenCandidate? _builtInCandidateFor(
  Set<String> anchors,
  List<String> settings,
) {
  ComicSource? source;
  for (final candidate in ComicSource.builtIn) {
    if (anchors.contains(siteKeyOfSourceKey(candidate.key))) {
      source = candidate;
      break;
    }
  }
  if (source == null) return null;

  final displayName = source.name;
  final config = ComicSourceSettings.fromSettings(settings);
  // 先判 R18 再判手动停用：两者文案不同，且用户要能从文案直接知道去开哪个
  // 开关（R18 是「设置 → 浏览」里的可见性开关；停用是漫画源页里的启用开关）。
  final hiddenByR18 = !config.r18SourcesVisible &&
      builtInR18ComicSourceKeys.contains(source.key.toLowerCase());
  final String? reason;
  if (hiddenByR18) {
    reason = '内置源「$displayName」未启用（R18 开关未打开；'
        '到「设置 → 浏览」打开「R18（18+）内置源」）';
  } else if (!source.isEnabled) {
    reason = '内置源「$displayName」已停用';
  } else {
    reason = null;
  }
  return SourceOpenCandidate(
    siteKey: siteKeyOfSourceKey(source.key),
    sourceKey: source.key,
    kind: SourceOpenCandidateKind.builtIn,
    displayName: displayName,
    unavailableReason: reason,
    r18Blocked: hiddenByR18,
  );
}

/// 自定义候选（JS 源 / 声明式源）；停用原因在这里先给出，便于合并文案。
///
/// 两种停用文案刻意不同：JS 源叫「已停用」，声明式源沿用改造前的
/// 「收藏所属源已停用；本地资料仍可使用」（历史侧会把它换成自己的措辞）。
SourceOpenCandidate _customCandidateFor(ComicSource source) {
  final isJs = isJsSourceKey(source.key);
  return SourceOpenCandidate(
    siteKey: siteKeyOfSourceKey(source.key),
    sourceKey: source.key,
    kind: isJs
        ? SourceOpenCandidateKind.js
        : SourceOpenCandidateKind.declarative,
    displayName: source.name,
    unavailableReason: source.isEnabled
        ? null
        : isJs
            ? 'JS 源「${source.name}」已停用'
            : '收藏所属源已停用；本地资料仍可使用',
  );
}

/// [typeValue] 是否是 [source] 的落库形态。
///
/// 只用于自定义 hash type 的消歧，不用于内置枚举 type：内置枚举的 int 值不可能
/// 等于任何 `custom_*` 的 hashCode。
///
/// ⚠️ 必须用**原始大小写**的裸 key 算哈希，不要用 [siteKeyOfSourceKey]：后者会
/// `toLowerCase` 做「站点等价」判断，而哈希比较必须原样 —— 落库 type 是
/// `'custom_<源声明的原始key>'.hashCode`，源作者写 `ManHuaGui` 就落
/// `ManHuaGui` 的哈希，用小写算永远不相等（大写 key 的源，其收藏/历史会因此
/// 误报「JS 源未安装」而打不开）。
///
/// 四个形态对应真实落库入口：
/// - `custom_<key>`：venera 导入映射（收藏/历史行）与声明式源收藏；
/// - `custom_js_<key>`：本仓 JS 源页面写收藏/历史（`ComicSource.key` 的形态）；
/// - `source.key`：兜底 `ComicSource.key` 本身；
/// - `bare`：`storageTypeOf` 在源已装时把导入形态归一成 `'<key>'.hashCode`
///   （见 69 号计划），也是 `CustomDownloadedItem.sourceKey` 的旧哈希口径。
bool _sourceDeclaresType(ComicSource source, int typeValue) {
  const prefix = 'custom_';
  const jsPrefix = 'custom_js_';
  final bare = bareSourceKeyOfSourceKey(source.key);
  return '$prefix$bare'.hashCode == typeValue ||
      '$jsPrefix$bare'.hashCode == typeValue ||
      source.key.hashCode == typeValue ||
      bare.hashCode == typeValue;
}
