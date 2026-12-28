// 漫画标题去干扰与相似度匹配（纯 Dart，不依赖 Flutter）。
//
// 使用场景：导入 venera 数据后，部分收藏条目没有来源 id，需要拿标题去反查。
// 原始标题通常带着 `【汉化组】`、`(C101)`、`[DL版]` 这类附加信息，直接搜索
// 只会得到噪音结果，所以先用 [stripTitleNoise] 剥出作品名，再拿搜索结果里
// 的候选标题与它做 [titleSimilarity] 比对，超过 [defaultTitleMatchThreshold]
// 的才采纳。
//
// 设计取舍：
// - 只剥「开头和结尾」，中间括号不动——`(仮)` 这类前后缀常是作品名的一部分；
// - 剥除是迭代的，因为噪音经常多层堆叠（`【组】【作者】作品名 [DL版] (C101)`）；
// - 相似度用 Levenshtein 归一化，标题很短，O(m*n) 完全够用，不引入第三方包；
// - 全部函数无副作用、无 I/O，便于单测覆盖边界。

/// 判定是否算匹配的默认阈值。
///
/// 0.85 是「一字之差的短标题」与「截然不同的标题」之间的经验分界：
/// `海贼王` 对同作者另一部 `海贼` 是 0.667，不应采纳；对 `海贼王（全彩）`
/// 归一化后是 1.0，应采纳。阈值过低会把「同作者不同作品」误判为匹配，
/// 过高则放过只差一个字的同一作品（反查成功的收益远大于偶尔误配一次）。
const double defaultTitleMatchThreshold = 0.85;

/// 从漫画标题里剥掉汉化组 / 展会 / 版本 / 作者等附加信息，只留作品名。
///
/// 反向搜索时要用干净的标题去搜——带一堆 `【汉化组】`、`(C101)`、`[DL版]`
/// 搜出来的结果全是噪音。
///
/// ## 核心矛盾：开头的方括号既可能是社团，也可能是作品名
///
/// 真实下载目录里大量存在 `[社团名(作者名)][作品名]` 这种结构：
///   `[Fatalpulse(朝凪)][畫礫26]` → `畫礫26`
///   `[きのこのみ][とらけるフランちゃん]` → `とらけるフランちゃん`
/// 如果只是「一轮一轮剥开头括号」，第二个方括号（真正的作品名）也会被剥掉，
/// 结果变成空串，反查直接失效。所以判断依据不能只看「在不在开头」，
/// 而要区分「括号外还有没有正文」。
///
/// ## 剥除规则
///
/// 1. **整串全是括号块**（块与块之间只有空白 / 分隔符，没有括号外的正文）：
///    作品名只可能藏在某个块里。此时从右往左挑第一个「不像噪音」的块，
///    把它的**内容**（去括号）作为作品名；单块标题无法与噪音区分，沿用旧的
///    保守行为返回空串；所有块都是噪音时返回空串。
///    —— 这条规则就是 `[社团(作者)][作品名]` 结构的解药：社团块被跳过，
///       作品名块被去括号保留。
/// 2. **括号外有正文**：正文就是作品名，把开头 / 结尾的括号块全部剥掉。
///    结尾的 `(仮)`、`[DL版]`，开头的 `【汉化组】`、`(C97)` 都在这一步清掉。
/// 3. 剥完后清掉残留的分隔符（`作品名 - [DL版]` → `作品名 -` → `作品名`）。
/// 4. 再剥结尾的第 N 话 / 卷号后缀：
///    ` - 第1話`、` 第12话`、` 第3巻`，以及 `作品名 12` 这种裸数字结尾。
/// 5. 最后若整段只是一个噪音词（`DL版`、`中国翻訳`、`[Chinese]` 这类），
///    返回空串——空标题拿去搜索只会得到全站噪音，调用方应据此放弃反查。
///
/// 括号内部允许再嵌一对**不同形态**的内层括号（真实标题里 `[サークル (作者)]`
/// 很常见），但不匹配同种括号自嵌套——避免把整个作品名连括号一起吃成噪音。
///
/// ## 关键不变量
///
/// 任何剥除动作都不能让结果变成空串；一旦某一步会把内容剥空，就停在那一步。
/// 这是「宁可少剥一个噪音，也不能把作品名吃掉」的兜底。
///
/// 示例：
///   `【汉化组】作品名 (C101) [作者] [DL版]`  → `作品名`
///   `[中国翻訳] 作品名 (コミック) [DL版]`    → `作品名`
///   `(C97) [サークル名 (作者)] 作品名`        → `作品名`
///   `[Fatalpulse(朝凪)][畫礫26]`              → `畫礫26`
///   `[milkberry, against(如月みゆ, すみい)][Lolita x Lolita]` → `Lolita x Lolita`
///   `［緑ソーダ］崩坏星穹铁道`                  → `崩坏星穹铁道`  // 社团块
///   `作品名 - 第1話`                          → `作品名`
///   `作品名 (仮)`                             → `作品名`   // 结尾括号，剥
///   `(仮) 作品名`                             → `作品名`   // 开头括号，剥
///   `作品名（中间）续`                        → 原样不动   // 中间括号，保留
String stripTitleNoise(String raw) {
  // 全角空格（U+3000）不是 Dart `trim()` 的空白，正则 `\s` 也不一定认它，
  // 统一先折叠成半角空格，后面所有逻辑只面对一种空白。
  var s = raw.replaceAll('\u3000', ' ').trim();
  if (s.isEmpty) return '';

  // 整串由括号块组成时走「挑作品名块」分支，绝不能按「剥开头括号」处理。
  if (_isBlocksOnly(s)) return _pickTitleFromBlocks(s);

  // 括号外还有正文：正文就是作品名，剥掉两侧的括号块。
  s = _stripTrailingBlocks(s);
  s = _stripLeadingBlocks(s);
  s = _cleanSeparators(s);
  s = _stripChapterSuffix(s);
  s = _cleanSeparators(s);

  if (s.isEmpty) return '';
  // 剩下的整段就是噪音词本身，说明这个标题里没有作品名。
  if (_noiseOnlyWord.hasMatch(normalizeForCompare(s))) return '';
  return s;
}

/// 归一化：小写、全角转半角、去除多余空白与标点。
///
/// 相似度比对前两侧都要过一遍，否则全角/半角、大小写、空格差异会拉低分数。
///
/// 具体做法：
/// 1. 全角 ASCII 可见字符（U+FF01..U+FF5E）统一减 0xFEE0 映射到半角（`ａ`→`a`、
///    `１`→`1`、`！`→`!`），全角空格 U+3000 直接丢弃；
/// 2. 中日韩标点（`、。・「」『』《》【】〔〕` 等）按 Unicode 区块整体丢弃，
///    只覆盖 CJK 符号区，不会误伤假名与汉字；
/// 3. 转小写（拉丁字母；假名与汉字不受影响，日文假名保持原样，不转罗马音）；
/// 4. 去掉全部空白与 `_ - . · : /` 等常见标点；
/// 5. **不做**语义级等价：不把繁体转简体、不把数字和汉字写数互换、不把假名
///    和罗马音互换。那些转换需要大词表，一旦做错会把不同作品洗成同一个；
///    这类差异交给 [titleSimilarity] 去扣分。
String normalizeForCompare(String raw) {
  if (raw.isEmpty) return '';
  final buffer = StringBuffer();
  for (final rune in raw.runes) {
    if (rune == _ideographicSpace) continue;
    if (rune >= _fullWidthAsciiStart && rune <= _fullWidthAsciiEnd) {
      // 全角 ASCII 减去 0xFEE0 即为半角，含全角标点。
      // 这里必须一并 toLowerCase：全角的 `Ａ` 映射后是 `A`，若不在同一分支
      // 转小写，`ＡＢＣ` 会留在 `ABC`，和 `abc` 不等价。
      final half = String.fromCharCode(rune - _fullWidthOffset).toLowerCase();
      if (_dropAsciiPunctuation.contains(half)) continue;
      buffer.write(half);
      continue;
    }
    if (_invisible.contains(rune)) continue;
    if (_isCjkPunctuation(rune)) continue;
    final char = String.fromCharCode(rune);
    if (_dropAsciiPunctuation.contains(char)) continue;
    buffer.write(char.toLowerCase());
  }
  return buffer.toString();
}

/// 两个标题的相似度，0.0 ~ 1.0。
///
/// 用 Levenshtein 编辑距离归一化：`1 - distance / max(len(a), len(b))`。
/// 两侧都会先过 [normalizeForCompare]，长度按 rune 而不是 UTF-16 码元计算
/// （emoji / 扩展区汉字是代理对，按码元算会把一个字当成两个编辑）。
///
/// 边界：两侧都空（通常是两个纯噪音标题）返回 1.0；只有一侧空返回 0.0。
/// 这里不按公式 `1 - 0/0` 走，除零会得到 NaN，比较时所有判断都失效。
/// 真正要排除「没剥出作品名」的情况，应判断 [stripTitleNoise] 结果是否为空，
/// 而不是依赖相似度。
double titleSimilarity(String a, String b) {
  final left = normalizeForCompare(a);
  final right = normalizeForCompare(b);
  if (left.isEmpty && right.isEmpty) return 1.0;
  if (left.isEmpty || right.isEmpty) return 0.0;
  if (left == right) return 1.0;

  final leftRunes = left.runes.toList(growable: false);
  final rightRunes = right.runes.toList(growable: false);
  final distance = _levenshteinDistance(leftRunes, rightRunes);
  final longest = leftRunes.length > rightRunes.length
      ? leftRunes.length
      : rightRunes.length;
  final similarity = 1 - distance / longest;
  // 浮点误差理论上不会越界，但契约写了 0~1 就夹住，免得调用方拿到 1.0000000002。
  if (similarity < 0) return 0.0;
  if (similarity > 1) return 1.0;
  return similarity;
}

// ---------------------------------------------------------------------------
// 剥除实现
// ---------------------------------------------------------------------------

/// 整串是否「除了括号块与分隔符，什么都没有」。
///
/// `[社团(作者)][作品名]`、`[DL版] [中国翻译]` 返回 true；
/// `[DL版] 作品名`、`作品名(仮)续` 返回 false。
bool _isBlocksOnly(String text) {
  var rest = text.trim();
  while (rest.isNotEmpty) {
    final match = _leadingBlock.firstMatch(rest);
    if (match == null) return false;
    rest = rest.substring(match.end).trim();
    if (rest.isEmpty) return true;
    final separator = _leadingSeparators.firstMatch(rest);
    if (separator != null) rest = rest.substring(separator.end).trim();
  }
  return true;
}

/// 从「整串都是括号块」的标题里挑出作品名。
///
/// 从右往左找第一个不是噪音的块：`[社团(作者)][作品名]` 里社团块带内层括号、
/// 常被 [_isNoiseBlock] 判为噪音，作品名块留下；`[A][B]` 两个都像作品名时
/// 取靠后的那个（下载目录的命名惯例是「社团在前、作品名在后」）。
///
/// 只有单个块时返回空串：单块标题与单块噪音（`[DL版]`、`(C101)`）无法区分，
/// 保留「无法确定就不猜」的旧行为，避免把噪音当成作品名去搜索。
String _pickTitleFromBlocks(String text) {
  final blocks = <String>[];
  for (final match in _anyBlock.allMatches(text)) {
    final block = match.group(0)!;
    blocks.add(block.substring(1, block.length - 1).trim());
  }
  if (blocks.length < 2) return '';

  for (var index = blocks.length - 1; index >= 0; index--) {
    // 这里**不做**裸数字剥离：块内内容是明确的标题，`What is this thing called
    // love 1` / `援助交配 6` 的卷号是标题的一部分，剥掉会让不同卷归一成同一个
    // 标题，反查时互相误配。只清掉首尾可能残留的分隔符。
    final candidate = _cleanSeparators(blocks[index]);
    if (candidate.isEmpty) continue;
    if (_isNoiseBlock(candidate)) continue;
    return candidate;
  }
  return '';
}

/// 反复剥掉结尾的括号块，直到没有或会把自己剥空。
String _stripTrailingBlocks(String text) {
  var s = text;
  for (var pass = 0; pass < _maxStripPasses; pass++) {
    final next = s.replaceFirst(_trailingBlock, '').trim();
    if (next == s || next.isEmpty) return s;
    s = next;
  }
  return s;
}

/// 反复剥掉开头的括号块，直到没有或会把自己剥空。
String _stripLeadingBlocks(String text) {
  var s = text;
  for (var pass = 0; pass < _maxStripPasses; pass++) {
    final next = s.replaceFirst(_leadingBlock, '').trim();
    if (next == s || next.isEmpty) return s;
    s = next;
  }
  return s;
}

/// 反复剥掉结尾的话数 / 卷号后缀。
///
/// 顺序很重要：先处理带分隔符 / 带「第」的形态，最后才处理 `作品名 12`
/// 这种只有裸数字的结尾——顺序反了会把 `作品名 第12話` 的「12」单独吃掉，
/// 留下 `作品名 第話` 这种残渣。
String _stripChapterSuffix(String text) {
  var s = text;
  for (var pass = 0; pass < _maxStripPasses; pass++) {
    final before = s;
    s = s.replaceFirst(_trailingChapterDash, '');
    s = s.replaceFirst(_trailingChapter, '');
    s = s.replaceFirst(_trailingBareNumber, '');
    s = s.trim();
    if (s == before) break;
  }
  return s;
}

/// 清掉剥除后残留在首尾的分隔符（`作品名 - [DL版]` → `作品名 -` → `作品名`）。
String _cleanSeparators(String text) {
  var s = text.replaceFirst(_trailingSeparators, '').trim();
  s = s.replaceFirst(_leadingSeparators, '').trim();
  return s;
}

/// 一个括号块的内容是否「只可能是噪音」。
///
/// 两类信号：已知的噪音词（语言 / 版本 / 汉化组标签），以及展会号（`C101`、
/// `AC2`、`013`）。作品名块通常含有假名 / 汉字 / 英文单词，不会被误判。
bool _isNoiseBlock(String content) {
  final normalized = normalizeForCompare(content);
  if (normalized.isEmpty) return true;
  if (_noiseOnlyWord.hasMatch(normalized)) return true;
  return _eventId.hasMatch(normalized);
}

// ---------------------------------------------------------------------------
// 剥除用正则
// ---------------------------------------------------------------------------

/// 括号内部允许出现的内容：普通字符，或一对**不同形态**的内层括号。
///
/// 写成「一对外层同种括号不得嵌套」的近似：内层可以是任意其他形态的括号
/// （`[サークル (作者)]`、`(コミック〔合集〕)`），但外层同种括号一旦出现就
/// 截断匹配，于是 `[a[b]]` 不会被整体当作一个噪音块吃掉。
const String _inner = r'(?:[^\[\]［］{}｛｝()（）【】〔〕]'
    r'|[\[［][^\[\]［］]*[\]］]'
    r'|[(（][^()（）]*[)）]'
    r'|[{｛][^{}｛｝]*[}｝]'
    r'|【[^【】]*】'
    r'|〔[^〔〕]*〕)*';

/// 各种括号的开 / 闭字符集合，用于拼「任意形态括号块」的正则。
///
/// `[` 在字符类里必须转义，`{`、`(` 在字符类里是字面量。
const String _openBracketChars = '[\\[［【{｛(（';
const String _closeBracketChars = '[\\]］】}｝)）';

/// 开头 / 结尾的任意形态括号块，以及「任意位置」的括号块。
final RegExp _leadingBlock =
    RegExp('^\\s*[$_openBracketChars]$_inner[$_closeBracketChars]');
final RegExp _trailingBlock =
    RegExp('[$_openBracketChars]$_inner[$_closeBracketChars]\\s*\$');
final RegExp _anyBlock =
    RegExp('[$_openBracketChars]$_inner[$_closeBracketChars]');

/// `作品名 - 第1話` / `作品名 - 12` / `作品名 — 第3集`：带分隔符的话数。
///
/// 数字后面可以跟一个字单位（简体与日文异体都覆盖）：话 / 話 / 集 / 部 /
/// 章 / 卷 / 巻 / 回 / 期 / 篇 / 編。**不能**用宽松的 `\s*$` 让单位可选——
/// `作品名 - Chapter 3` 这种英文标题会被整段剥掉。数字后面必须是结尾或空格，
/// 于是 `The Title - Chapter 3` 只能剥掉 ` 3`，留下可辨认的作品名。
final RegExp _trailingChapterDash = RegExp(
  r'\s*[-–—~〜]\s*第?\s*\d+\s*[話话集部章卷巻回期篇編]?\s*$',
);

/// `作品名 第12話` / `作品名 第3巻`：不带分隔符但带「第」的话数 / 卷数。
/// 带「第」已经是很强的信号，单位可以省略。
final RegExp _trailingChapter =
    RegExp(r'\s*第\s*\d+\s*[話话集部章卷巻回期篇編]?\s*$');

/// `作品名 12`：结尾裸数字（部分站点导出时把话数当独立字段拼在标题后）。
///
/// 只有「空白 + 1~3 位数字」才剥：4 位数字更可能是作品名的一部分
/// （`作品名 2077`、`作品名 1984`），误剥代价高于收益。
final RegExp _trailingBareNumber = RegExp(r'\s+\d{1,3}\s*$');

/// 剥掉噪音块后残留在首尾的分隔符。
final RegExp _leadingSeparators = RegExp(r'^\s*[-–—_·:：|｜,，、/]+\s*');
final RegExp _trailingSeparators = RegExp(r'\s*[-–—_·:：|｜,，、/]+\s*$');

/// 展会号 / 活动号：`C101`、`AC2`、`013`、`COMIC1` 这类，归一化后只剩字母数字。
///
/// 只在「整串都是括号块」的挑选环节用来排除噪音块，不参与最终的空串判断——
/// 否则 `2077` 这种纯数字作品名会被误杀。
final RegExp _eventId = RegExp(r'^[a-z]{0,8}\d{1,4}$');

/// 纯噪音词：整段归一化后等于其中任一，说明标题里没有作品名。
///
/// 只收高置信度的词。`翻译`、`作品`、`修正` 这类可能本身就是作品名的一部分，
/// 故意不放——误杀一个真标题的代价比漏掉一个纯噪音标题高得多。
final RegExp _noiseOnlyWord = RegExp(
  r'^(?:dl版|dlsite|sample|sample版|中国翻译|中國翻譯|中国翻訳|中國翻訳|'
  r'汉化|漢化|汉化版|漢化版|汉化组|漢化組|个人汉化|個人漢化|汉化社|漢化社|'
  r'翻译|翻譯|翻译版|翻譯版|翻译组|翻譯組|'
  r'無修正|无修正|修正版|同人志|同人誌|同人|中文版|日文版|英文版|'
  r'中文|日文|英文|english|chinese|japanese|digital|ebook|epub|pdf|'
  r'aigenerated|ai翻译|ai漢化|ai汉化|decensored|uncensored|ongoing|'
  r'completed|complete|raw|tl|translated|translation|全彩版|全彩|'
  r'无码|無碼|破解版|高清)$',
);

const int _maxStripPasses = 16;
const int _ideographicSpace = 0x3000;
const int _fullWidthAsciiStart = 0xFF01;
const int _fullWidthAsciiEnd = 0xFF5E;
const int _fullWidthOffset = 0xFEE0;

/// 会被直接丢弃的 ASCII 标点与空白。
///
/// 全角版本（`！`、`（）`、`：` 等）先减 0xFEE0 映射成半角，再命中同一集合。
const Set<String> _dropAsciiPunctuation = {
  ' ', '\t', '\n', '\r', '\f', '\v',
  '_', '-', '.', '·', ':', '/', '\\', '|', '~', '^',
  '!', '?', ',', ';', '"', "'", '`', '(', ')', '[', ']', '{', '}',
  '<', '>', '+', '=', '*', '&', '%', r'$', '#', '@',
};

/// 会被丢弃的零宽 / 不可见字符（标题里偶尔混进 BOM 或零宽空格）。
const Set<int> _invisible = {
  0x00AD, // soft hyphen
  0x200B, 0x200C, 0x200D, 0x200E, 0x200F,
  0xFEFF,
};

/// CJK 标点所在区块。只丢这些区块内的字符，假名（0x3040+）与汉字不受影响。
const List<(int, int)> _cjkPunctuationRanges = [
  (0x3000, 0x303F), // CJK 符号与标点：、。「」『』《》【】〔〕＜＞
  (0x1F000, 0x1F1FF), // emoji 前的保留区（不在此处处理，仅占位说明）
  (0xFE10, 0xFE1F), // 竖排形式的标点
  (0xFE30, 0xFE4F), // CJK 兼容形式：︱︳︵︶
];

bool _isCjkPunctuation(int rune) {
  for (final (start, end) in _cjkPunctuationRanges) {
    if (rune >= start && rune <= end) return true;
  }
  return false;
}

// ---------------------------------------------------------------------------
// Levenshtein
// ---------------------------------------------------------------------------

/// 标准 Levenshtein 编辑距离（插入 / 删除 / 替换各计 1）。
///
/// 两行滚动数组，空间 O(min(m, n))。标题通常不到 100 个字符，时间 O(m×n)
/// 完全够用，不做位并行优化以保持可读性。
int _levenshteinDistance(List<int> a, List<int> b) {
  if (a.isEmpty) return b.length;
  if (b.isEmpty) return a.length;

  // 让短的那个当列，滚动数组只需短边长度。
  final shorter = a.length <= b.length ? a : b;
  final longer = a.length <= b.length ? b : a;
  final columns = shorter.length;
  var previous = List<int>.generate(columns + 1, (index) => index);
  var current = List<int>.filled(columns + 1, 0);

  for (var row = 1; row <= longer.length; row++) {
    current[0] = row;
    final outside = longer[row - 1];
    for (var column = 1; column <= columns; column++) {
      final substitution = previous[column - 1] +
          (outside == shorter[column - 1] ? 0 : 1);
      final deletion = previous[column] + 1;
      final insertion = current[column - 1] + 1;
      var best = deletion < insertion ? deletion : insertion;
      if (substitution < best) best = substitution;
      current[column] = best;
    }
    final swap = previous;
    previous = current;
    current = swap;
  }
  return previous[columns];
}
