/// 封面地址归一的**唯一实现**：处理 nhentai 导入数据里被重复追加的图片扩展名。
///
/// ## 为什么会有双后缀（实测结论）
///
/// venera 侧（12-06 导出的真实 `.venera` 包，`local_favorite.db` +
/// `history.db`）里 nhentai 的封面地址有两种坏形态：
///
/// ```text
/// https://t3.nhentai.net/galleries/3253883/cover.webp.webp   ← 735 条
/// https://t9.nhentai.net/galleries/3384078/cover.jpg.webp    ← 38 条
/// ```
///
/// 真实封面文件名只有 `cover.webp` / `cover.jpg` / `cover.png`（nhentai 的
/// `data-src` 原值；包内同源数据里 487 条 `cover.jpg`、114 条 `cover.webp`、
/// 33 条 `cover.png` 都是能显示的）。追加的那个后缀**恒为 `webp`**：
/// 原来是 `cover.webp` 的变成 `.webp.webp`，原来是 `cover.jpg` 的变成
/// `.jpg.webp`。所以 `.jpg.webp` 的正确还原目标是 `cover.jpg` 而**不是**
/// `cover.webp` —— 依据就是"被追加的是常量 webp、前半段才是站点原值"，
/// 这也同时解释了两种形态为什么都只出现一次 `webp` 追加。
///
/// 这些地址必然 404（nhentai 没有 `cover.webp.webp` 这个文件），
/// 表现就是收藏/历史封面大面积显示占位符。
///
/// ## 为什么只在 nhentai 域上应用
///
/// 把整包 2372 条收藏 + 1796 条历史全过了一遍：**双后缀只出现在
/// `type == 264196719`（nhentai）**，且 host 全是 `t{1,2,3,4,9}.nhentai.net`，
/// 其它源（wnacg / h-comic / jm / jcomic 的 R2 站等）一条都没有。
///
/// 反过来，`photo.jpg.webp` 这种"原图 jpg、由图片代理转成 webp"的命名在
/// 真实站点上是合法存在的；若把一个通用的去重规则套到所有源上，就会把这类
/// 合法地址改坏。因此规则本身做成通用纯函数，但**入口只有 nhentai 域一个**。
///
/// ## 只在哪两处调用
///
/// 1. `user_data_transfer_venera.dart`：解包时归一 → **新导入**落库即干净；
/// 2. `FavoriteItem` / `History` 的持久化读取（`fromRow` / `fromMap` /
///    主构造）：→ **已入库的旧数据**显示时也能修好，不改库。
///
/// 在线详情页等**实时源**返回的地址不经过这里：那里的 URL 由站点当下给出，
/// 不存在被 venera 追加后缀的问题。
library;

/// 项目口径的图片扩展名（与 `illust_cover_size` / 下载侧一致）。
const Set<String> _imageExtensions = <String>{'webp', 'jpg', 'jpeg', 'png'};

/// 尾部「图片扩展名 + 图片扩展名」。锚 `$`，只匹配字符串末尾。
final RegExp _duplicateImageExtension =
    RegExp(r'\.(webp|jpe?g|png)\.(webp|jpe?g|png)$', caseSensitive: false);

/// 去掉尾部重复的图片扩展名，返回新字符串；没有重复则原样返回。
///
/// 纯函数：不做 URL 解析、不补 scheme、不动 host / query / fragment，
/// 只对字符串**末尾**的扩展名做减法，所以 `//t1.nhentai.net/a/cover.webp.webp`
/// 这种协议相对地址会被原样保留前缀。
///
/// 什么情况下才删最后一个扩展名（两条之一）：
/// - 最后一个扩展名是 `webp`：venera 追加的就是它（见文件头实测）；
/// - 两个扩展名相同：`cover.jpg.jpg` / `cover.png.png` 这种重复追加。
///
/// 刻意**不**处理 `.png.jpg` / `.webp.jpg` / `.jpg.png`：它们是"原图某种格式、
/// 又被另一种编码另存"的合法命名形态，删掉会把好地址改坏。实测包内也不存在
/// 这两种组合（只有 `webp.webp` 1170 条与 `jpg.webp` 66 条）。
String stripDuplicateImageExtension(String value) {
  if (value.isEmpty) return value;
  var result = value;
  // 理论上只会追加一次；用循环兜住「追加了多次」的脏数据（最多 8 层）。
  for (var guard = 0; guard < 8; guard++) {
    final match = _duplicateImageExtension.firstMatch(result);
    if (match == null) break;
    final first = match.group(1)!.toLowerCase();
    final last = match.group(2)!.toLowerCase();
    if (!_imageExtensions.contains(first) || !_imageExtensions.contains(last)) {
      break;
    }
    if (last != 'webp' && last != first) break;
    // 正则锚了 `$`，group(2) 就是字符串末尾那一段扩展名：切掉「点 + 最后一个
    // 扩展名」。Dart 的 Match 没有「按 group 取偏移」的方法（`start` 只给整体
    // 匹配起点），所以用长度反推。
    final lastLength = match.group(2)!.length;
    result = result.substring(0, result.length - lastLength - 1);
  }
  return result;
}

/// nhentai 封面地址归一；非 nhentai 地址原样返回（只 trim）。
///
/// 两步，都只对 nhentai 域生效：
/// 1. **协议相对补 `https:`** —— venera 包里 nhentai 封面大量是
///    `//t1.nhentai.net/...`（收藏 781 条、历史 50 条）。本仓判定"能不能联网取图"
///    的口径是 `scheme` 必须是 http/https（`work_cover_resolver._isOnlineCover`），
///    所以不补 scheme 的协议相对地址会被当成**本地文件路径**去 `exists()`，
///    结果直接落到占位符。补 `https:` 与两条既有实现完全一致：内置 nhentai
///    网络层（`nhentai_main_network`）和 EH 封面归一（`normalizeEhCoverUrl`）
///    都是这么处理的。
/// 2. 去掉重复图片扩展名（[stripDuplicateImageExtension]）。
///
/// 保留 query / fragment / port / userInfo（用 [Uri.replace] 只换 path，
/// 与 `normalizeEhCoverUrl` 的写法一致）。
///
/// 边界：重复扩展名只认**字符串最末尾**（或 `uri.path` 的最末尾）。带 query 的
/// `.../cover.webp.webp?x=1` 会被快路径原样返回——实测包里 nhentai 封面没有这种
/// 形态（带 query 的都是 jcomic 的 R2 站），不做猜测性改写。
String normalizeNhentaiCoverUrl(String url) {
  final raw = url.trim();
  if (raw.isEmpty) return '';
  final needsScheme = raw.startsWith('//');
  // 快路径：既不是协议相对、也没有重复扩展名的行（绝大多数）直接返回，
  // 避免给每一行收藏 / 历史上万次 Uri 解析。
  if (!needsScheme && !_duplicateImageExtension.hasMatch(raw)) {
    return raw;
  }
  final withScheme = needsScheme ? 'https:$raw' : raw;
  final uri = Uri.tryParse(withScheme);
  if (uri == null) return withScheme;
  final host = uri.host.toLowerCase();
  if (host != 'nhentai.net' && !host.endsWith('.nhentai.net')) {
    // 别的站点即便带双后缀也不动：`.jpg.webp` 在真实 CDN 上是合法的转码命名；
    // 协议相对也原样保留，不替别的源补 scheme。实测包内协议相对只有 nhentai。
    return raw;
  }
  final path = uri.path;
  final stripped = stripDuplicateImageExtension(path);
  if (stripped == path) return withScheme;
  return uri.replace(path: stripped).toString();
}
