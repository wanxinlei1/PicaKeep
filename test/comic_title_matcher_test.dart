import 'package:picakeep/foundation/comic_title_matcher.dart';
import 'package:test/test.dart';

void main() {
  group('stripTitleNoise', () {
    // 任务说明里给出的 9 条基线，任何一条不过都说明剥除规则退化。
    const baselineCases = <String, String>{
      '【组】【作者】作品名 [DL版] (C101)': '作品名', // 多层堆叠
      '［组］作品名（C101）': '作品名', // 全角括号
      '作品名(仮)续': '作品名(仮)续', // 中间括号保留
      '[DL版]': '', // 纯噪音，没有作品名
      '': '', // 空输入
      '普通作品名': '普通作品名', // 没有噪音
      '作品名 - 第1話': '作品名', // 话数后缀
      '作品名 第12话': '作品名', // 话数后缀（无分隔符）
      '  作品名  ': '作品名', // 前后空格
    };

    for (final entry in baselineCases.entries) {
      test('基线：`${entry.key}` → `${entry.value}`', () {
        expect(stripTitleNoise(entry.key), entry.value);
      });
    }

    // 文档注释里声明的示例，逐条锁死，防止改正则时悄悄改坏。
    const docCases = <String, String>{
      '【汉化组】作品名 (C101) [作者] [DL版]': '作品名',
      '[中国翻訳] 作品名 (コミック) [DL版]': '作品名',
      '(C97) [サークル名 (作者)] 作品名': '作品名',
      '作品名 (仮)': '作品名',
      '(仮) 作品名': '作品名',
      '作品名（中间）续': '作品名（中间）续',
    };

    for (final entry in docCases.entries) {
      test('示例：`${entry.key}` → `${entry.value}`', () {
        expect(stripTitleNoise(entry.key), entry.value);
      });
    }

    test('三层堆叠的噪音全部剥掉，且中间的作品名不被吃掉', () {
      expect(
        stripTitleNoise('【汉化组】【作者】作品名【無修正】 (C101) [DL版]'),
        '作品名',
      );
    });

    test('只有括号内容时返回空串', () {
      expect(stripTitleNoise('(C101)'), '');
      expect(stripTitleNoise('【汉化组】'), '');
      expect(stripTitleNoise('{标签}'), '');
      expect(stripTitleNoise('(C101) [DL版] 【汉化组】'), '');
    });

    test('剥掉括号后只剩噪音词，也返回空串而不是噪音词本身', () {
      // 裸 `DL版` 这类词拿去搜索只会命中全站，必须当作「没有作品名」。
      expect(stripTitleNoise('DL版'), '');
      expect(stripTitleNoise('[DL版] DL版'), '');
      expect(stripTitleNoise('中国翻訳 [DL版]'), '');
    });

    test('日文标题带噪音', () {
      expect(
        stripTitleNoise('[DL版] 【コミック】ようこそ実力至上主義の教室へ (C97)'),
        'ようこそ実力至上主義の教室へ',
      );
      expect(stripTitleNoise('作品名 第3巻 第2話'), '作品名');
    });

    test('英文标题带噪音', () {
      expect(
        stripTitleNoise('[Digital] The Title (C101) [English]'),
        'The Title',
      );
      // 英文标题的 `Chapter N` 没有对应中文字单位，只会剥掉裸数字 N，
      // 留下的 `The Title - Chapter` 仍能被相似度识别，不会被整段清空。
      expect(stripTitleNoise('The Title - Chapter 3'), 'The Title - Chapter');
      expect(stripTitleNoise('[TL] The Title 12'), 'The Title');
    });

    test('中文标题带噪音', () {
      expect(
        stripTitleNoise('【组名】关于我转生成为史莱姆这档事（C99）【中文】'),
        '关于我转生成为史莱姆这档事',
      );
      expect(stripTitleNoise('作品名【第12話】'), '作品名');
    });

    test('全角/半角混用的括号都能剥', () {
      expect(stripTitleNoise('｛标签｝作品名（C101）'), '作品名');
      expect(stripTitleNoise('作品名 ［DL版］'), '作品名');
      expect(stripTitleNoise('作品名 ｛标签｝'), '作品名');
    });

    test('括号内嵌套另一种括号时整体剥掉', () {
      expect(stripTitleNoise('[サークル名 (作者)] 作品名'), '作品名');
      expect(stripTitleNoise('作品名 [サークル (作者) {副标题}]'), '作品名');
    });

    test('作品名本身以括号结尾时只剥一层，不连名带括号一起吃', () {
      // `作品名(中)` 是结尾括号，会被剥；这是文档注释里声明的行为。
      // 但如果剥完就没有内容了，返回空串而不是半个名字。
      expect(stripTitleNoise('(仮)'), '');
    });

    test('不剥中间的括号块（可能是作品名的一部分）', () {
      expect(stripTitleNoise('作品名(仮)续'), '作品名(仮)续');
      expect(stripTitleNoise('这样【关键词】也可以'), '这样【关键词】也可以');
    });

    test('剥完残留的分隔符会被清掉', () {
      expect(stripTitleNoise('作品名 - [DL版]'), '作品名');
      expect(stripTitleNoise('[DL版] - 作品名'), '作品名');
      expect(stripTitleNoise('作品名 -- 第1話'), '作品名');
    });

    test('作品名本身以数字结尾（数字前无空格）不被误剥', () {
      expect(stripTitleNoise('2077'), '2077');
      expect(stripTitleNoise('[DL版] 2077'), '2077');
      // 4 位数字即便前面有空格也保留：更可能是作品名而不是话数。
      expect(stripTitleNoise('作品名 2077'), '作品名 2077');
    });

    test('全角空格与普通空格同等处理', () {
      expect(stripTitleNoise('\u3000作品名\u3000'), '作品名');
    });

    test('重复调用收敛：结果再过一遍不再变化', () {
      const noisy = '【汉化组】作品名 (C101) [作者] [DL版]';
      final once = stripTitleNoise(noisy);
      expect(stripTitleNoise(once), once);
    });
  });

  // 主力机真实下载目录里的回归样本：`[社团名(作者名)][作品名]`。
  //
  // 这类结构曾把「作品名」当成噪音一起剥掉（第二个方括号被当成社团），
  // 44 条真实目录名被剥成空串，反查直接失效。下面 14 条全部来自真实目录，
  // 一条都不能再回到空串。
  group('真实目录：`[社团(作者)][作品名]` 结构', () {
    const realCases = <String, String>{
      '[Fatalpulse(朝凪)][畫礫26]': '畫礫26',
      '[Marked-two(スガヒデオ)][Marked Girls vol.18]': 'Marked Girls vol.18',
      '[Marked-two(スガヒデオ)][Marked-girls Vol.7(乾物妹!うまるちゃん)]':
          'Marked-girls Vol.7(乾物妹!うまるちゃん)',
      '[Novia(羅ぶい)][俺とメイドの入れ替わりライフ]': '俺とメイドの入れ替わりライフ',
      '[Number2(たくじ)][たくじ本2017なつ]': 'たくじ本2017なつ',
      '[Part K(羊羽忍)][わたくしのますたぁ]': 'わたくしのますたぁ',
      '[cherrypepper(Yukian)][SUMMER VERSION]': 'SUMMER VERSION',
      '[ciaociao(あらきかなお)][ユニコーンはおりこう]': 'ユニコーンはおりこう',
      '[milkberry(如月みゆ)][放课后のないしょ]': '放课后のないしょ',
      '[milkberry, against(如月みゆ, すみい)][Lolita x Lolita]':
          'Lolita x Lolita',
      '[きのこのみ(kino)][Daydream Garden]': 'Daydream Garden',
      '[きのこのみ(kino, konomi)][ごめんね☆フランドールちゃん]':
          'ごめんね☆フランドールちゃん',
      '[きのこのみ、むらさきいろのよる(kino、むらさき)][ご注文は初恋ですか]':
          'ご注文は初恋ですか',
      '[セカンドカラー (たいぷはてな)][ 木组みの街を步いてたら美味しそうな子供が居たのでごちそうになりました][中国翻译]':
          '木组みの街を步いてたら美味しそうな子供が居たのでごちそうになりました',
    };

    for (final entry in realCases.entries) {
      test('真实样本：`${entry.key}` → `${entry.value}`', () {
        final stripped = stripTitleNoise(entry.key);
        expect(stripped, entry.value);
        expect(stripped, isNotEmpty, reason: '作品名被剥成空串就是本 bug 复发');
      });
    }

    test('末尾的语言标签块不会顶替作品名', () {
      // 作品名块 + 语言块时，从右往左跳过噪音块，仍然拿到作品名。
      expect(
        stripTitleNoise('[社團(作者)][作品名][中国翻译]'),
        '作品名',
      );
      expect(
        stripTitleNoise('[社團(作者)][作品名][DL版]'),
        '作品名',
      );
      expect(
        stripTitleNoise('[社團(作者)][作品名][AI Generated]'),
        '作品名',
      );
    });

    test('作品名块在前、版本块在后时也取作品名', () {
      expect(
        stripTitleNoise('[作品名][DL版]'),
        '作品名',
      );
    });

    test('作品名块里的卷号保留，不与其他卷归一成同一个标题', () {
      // 块内内容是明确的标题，卷号属于标题；剥掉会让不同卷互相误配。
      expect(
        stripTitleNoise('[少女騎士團(大槍葦人)][What is this thing called love 1]'),
        'What is this thing called love 1',
      );
      expect(
        stripTitleNoise('[少女騎士團(大槍葦人)][What is this thing called love 2]'),
        'What is this thing called love 2',
      );
      expect(
        stripTitleNoise('[アットホーム酒家(たくのみ)][援助交配 6]'),
        '援助交配 6',
      );
    });

    test('全角方括号只有一侧时也能识别为「整串都是括号块」', () {
      // `［缶ソーダ]`、`[缶ソーダ］` 这类输入法半对在真实目录里存在，
      // 不认就会让整个名字卡在括号里出不来。
      expect(stripTitleNoise('[社团(作者)][作品名］'), '作品名');
      expect(stripTitleNoise('［社团(作者)］[作品名]'), '作品名');
      expect(
        stripTitleNoise('[misoya]-[缘份又到了-春日野穹]-(AI Generated)'),
        '缘份又到了-春日野穹',
      );
    });

    test('整串都是括号块但全是噪音时仍然返回空串', () {
      expect(stripTitleNoise('[DL版][中国翻译]'), '');
      expect(stripTitleNoise('[C101][C102]'), '');
      expect(stripTitleNoise('(C101)[DL版]【汉化组】'), '');
    });

    test('单个括号块无法与噪音区分，沿用返回空串的保守行为', () {
      expect(stripTitleNoise('[作品名]'), '');
      expect(stripTitleNoise('(C101)'), '');
      expect(stripTitleNoise('【汉化组】'), '');
    });

    test('新结构的结果再过一遍不再变化', () {
      const samples = [
        '[Fatalpulse(朝凪)][畫礫26]',
        '[きのこのみ][とらけるフランちゃん]',
        '[セカンドカラー (たいぷはてな)][ 木组みの街を步いてたら美味しそうな子供が居たのでごちそうになりました][中国翻译]',
      ];
      for (final sample in samples) {
        final once = stripTitleNoise(sample);
        expect(stripTitleNoise(once), once, reason: sample);
      }
    });
  });

  group('normalizeForCompare', () {
    test('全角字母数字与半角等价', () {
      expect(normalizeForCompare('ＡＢＣ１２３'), normalizeForCompare('ABC123'));
      expect(normalizeForCompare('ＡＢＣ１２３'), 'abc123');
      expect(normalizeForCompare('ａｂｃ'), 'abc');
    });

    test('全角标点被丢弃，不会残留为半角标点', () {
      expect(normalizeForCompare('ａ：ｂ！'), 'ab');
      expect(normalizeForCompare('（ａ）'), 'a');
    });

    test('大小写等价', () {
      expect(normalizeForCompare('Title'), normalizeForCompare('TITLE'));
      expect(normalizeForCompare('AbC'), 'abc');
    });

    test('空白与标点差异被忽略', () {
      expect(normalizeForCompare('a b'), normalizeForCompare('ab'));
      expect(normalizeForCompare('a-b_c'), normalizeForCompare('abc'));
      expect(normalizeForCompare('a：b'), normalizeForCompare('a:b'));
      expect(normalizeForCompare('a：b'), 'ab');
      expect(normalizeForCompare('\u3000a\u3000b'), 'ab');
    });

    test('日文假名保持原样，不转罗马音', () {
      expect(normalizeForCompare('ワンピース'), 'ワンピース');
      expect(normalizeForCompare('『ワンピース』'), 'ワンピース');
      expect(normalizeForCompare('ひらがな'), 'ひらがな');
      expect(normalizeForCompare('漢字ｶﾞ'), '漢字ｶﾞ');
    });

    test('中日韩标点被丢弃，汉字与假名不受影响', () {
      expect(normalizeForCompare('海賊王。、！'), '海賊王');
      expect(normalizeForCompare('《作品》'), '作品');
      expect(normalizeForCompare('【作品】'), '作品');
    });

    test('空输入与纯标点输入返回空串', () {
      expect(normalizeForCompare(''), '');
      expect(normalizeForCompare('   '), '');
      expect(normalizeForCompare('---'), '');
      expect(normalizeForCompare('【】'), '');
    });
  });

  group('titleSimilarity', () {
    test('完全相同 → 1.0', () {
      expect(titleSimilarity('海贼王', '海贼王'), 1.0);
      expect(titleSimilarity('', ''), 1.0);
    });

    test('一字之差接近 1.0', () {
      final score = titleSimilarity('海贼王', '海贼王x');
      expect(score, closeTo(0.75, 1e-9));
      expect(score, greaterThan(0.5));
      final longer = titleSimilarity('ようこそ実力至上主義の教室へ', 'ようこそ実力至上主義の教室');
      expect(longer, greaterThan(0.9));
    });

    test('完全不同接近 0', () {
      expect(titleSimilarity('海贼王', '火影忍者'), 0.0);
      expect(titleSimilarity('abc', 'xyz'), 0.0);
    });

    test('空串边界', () {
      expect(titleSimilarity('', 'abc'), 0.0);
      expect(titleSimilarity('abc', ''), 0.0);
      expect(titleSimilarity('   ', ''), 1.0); // 归一化后两边都空
    });

    test('归一化后相同 → 1.0', () {
      expect(titleSimilarity('ＡＢＣ', 'abc'), 1.0);
      expect(titleSimilarity('海賊王', '海賊王！'), 1.0);
      // 全角冒号会被丢弃，全角连字符映射成半角后同样被丢弃。
      expect(titleSimilarity('标题：副标题', '标题副标题'), 1.0);
      expect(titleSimilarity('The  Title', 'The-Title'), 1.0);
    });

    test('对称：交换两侧不改变结果', () {
      const left = 'ようこそ実力至上主義の教室へ';
      const right = 'ようこそ実力至上主義の教室';
      expect(
        titleSimilarity(left, right),
        closeTo(titleSimilarity(right, left), 1e-12),
      );
    });

    test('结果始终落在 0.0 ~ 1.0', () {
      final samples = [
        ('', ''),
        ('', 'a'),
        ('海贼王', '海贼王'),
        ('a' * 40, 'b'),
        ('漢字テスト', '漢字テスト2'),
      ];
      for (final (a, b) in samples) {
        final score = titleSimilarity(a, b);
        expect(score, inInclusiveRange(0.0, 1.0), reason: '$a vs $b');
      }
    });

    test('按 rune 计长度：emoji / 扩展区汉字只算一个字符', () {
      // 单个代理对字符替换成另一个，距离应为 1，相似度 1 - 1/2 = 0.5。
      expect(titleSimilarity('a\u{1F600}', 'a\u{1F601}'), 0.5);
      expect(titleSimilarity('\u{20000}\u{20001}', '\u{20000}'), 0.5);
    });
  });

  group('端到端：剥噪音 → 比对', () {
    test('带噪音标题剥完与干净标题相似度达到阈值', () {
      final stripped = stripTitleNoise('【汉化组】海贼王 (C101) [作者] [DL版]');
      expect(stripped, '海贼王');
      final score = titleSimilarity(stripped, '海贼王');
      expect(score, greaterThanOrEqualTo(defaultTitleMatchThreshold));
      expect(score, 1.0);
    });

    test('搜索结果里带话数的候选标题也能匹配', () {
      final stripped = stripTitleNoise('[DL版] 海贼王 第12話');
      expect(stripped, '海贼王');
      // 候选标题本身带话数后缀，未先剥时相似度会掉下来——
      // 所以比对前两侧都应该剥，这里验证剥完之后的结论。
      final candidate = stripTitleNoise('海贼王 - 第1話');
      expect(titleSimilarity(stripped, candidate), 1.0);
    });

    test('不相关的搜索结果低于阈值，不会被误采纳', () {
      final stripped = stripTitleNoise('【汉化组】海贼王 (C101) [作者] [DL版]');
      final score = titleSimilarity(stripped, '火影忍者');
      expect(score, lessThan(defaultTitleMatchThreshold));
    });

    test('没剥出作品名（空串）时，调用方可直接放弃，相似度不应误报 1', () {
      final stripped = stripTitleNoise('[DL版] (C101)');
      expect(stripped, '',
          reason: '空串是「没有作品名」的信号，调用方据此跳过反查');
      // 空串与任意候选匹配为 0，不会因为两边都空而误判。
      expect(stripTitleNoise('[DL版]'), '');
      expect(titleSimilarity('', '海贼王'), 0.0);
    });

    test('闸值常量落在合理区间', () {
      expect(defaultTitleMatchThreshold, greaterThan(0.5));
      expect(defaultTitleMatchThreshold, lessThanOrEqualTo(1.0));
    });
  });
}
