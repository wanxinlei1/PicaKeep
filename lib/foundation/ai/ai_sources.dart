import 'ai_js_sources.dart';

const aiSourcePicacg = 'picacg';
const aiSourceJm = 'jm';
const aiSourceEhentai = 'ehentai';
const aiSourceNhentai = 'nhentai';
// 第十八轮新增在线源。
const aiSourcePixiv = 'pixiv';
const aiSourceKomiic = 'komiic';

const aiSources = <String>{
  aiSourcePicacg,
  aiSourceJm,
  aiSourceEhentai,
  aiSourceNhentai,
  aiSourcePixiv,
  aiSourceKomiic,
};

/// AI 协议支持的来源：6 个内置源，或合法 JS 自定源形态（`custom_js_<key>`）。
///
/// **不要求**该 JS 源已安装/已启用/已选中/能力开关已开：这里只回答「AI 认不认
/// 这个 sourceKey」。当前能不能用（选中 ∩ 可用 ∩ 开关）由
/// `aiActiveJsSourceKeys()` / `_visibleAiSourceKeys()` 在可见性与 dispatch 层
/// 过滤——与内置源「认识 6 个内置源，但 R18 关闭时隐藏其中 4 个」同一分层。
bool isSupportedAiSource(String source) =>
    aiSources.contains(source) || isAiJsSourceKey(source);

String? normalizeAiSource(Object? value) {
  final source = value?.toString().trim();
  if (source == null || source.isEmpty) return null;
  // 内置源与别名不区分大小写（模型常传 `JM` / `Pix` 等）；JS 源 key 区分
  // 大小写，必须走下面的原样分支，不能把 lower 结果当返回值。
  final lower = source.toLowerCase();
  if (lower == 'eh' || lower == 'e-hentai' || lower == 'exhentai') {
    return aiSourceEhentai;
  }
  if (lower == 'nh' || lower == 'n-hentai') {
    return aiSourceNhentai;
  }
  if (lower == 'pix' || lower == 'p站') {
    return aiSourcePixiv;
  }
  // Komiic 的下载/历史/收藏侧历史遗留 sourceKey 写作大写 `'Komiic'`，
  // 但源注册与 AI 工具统一用小写 `komiic`；这里显式归一化，
  // 避免模型传 'Komiic' 时被判为不支持源。
  if (lower == 'komiic') {
    return aiSourceKomiic;
  }
  if (aiSources.contains(lower)) return lower;
  // 127 号计划：JS 自定源保留大小写原样接受（`custom_js_<key>`，key 可能含大写）。
  // 前缀本身也按原样匹配（`CUSTOM_JS_x` 不算），避免把大小写错误的 key 误当合法。
  if (isAiJsSourceKey(source)) return source;
  return null;
}
