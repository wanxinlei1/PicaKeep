/// 分享清单广场 · 虚构样例数据。
///
/// 全部作品名、作者笔名、发布者昵称均为原创虚构，不对应任何真实作品或站点；
/// 封面不配图，由 `widgets/cover_art.dart` 用主题色自绘。
///
/// 关键字约定：
/// * 全年龄档显示：5 份全年龄清单 + 2 份混合清单（各筛掉 2 条 R18 条目）= 7 份；
/// * R18 档显示：全部 10 份（5 全年龄 + 2 混合 + 3 仅 R18）；
/// * 混合清单的两条 R18 条目只放在 `safe: false` 上，全年龄档经
///   [ShareList.visibleItems] 过滤后条数、封面、展开条数都不会带出它们。
/// * R18 只体现在标签、锁定徽标与克制的成人向文案；没有任何露骨内容。
library;

import 'models.dart';

// ───────────────────────────── 作品条目 ─────────────────────────────
// 全年龄条目。

const ShareItem _catOldShop = ShareItem(
  title: '猫与旧书店',
  author: '林见鹿',
  source: '本地收藏',
  tag: '短篇',
  sourceName: 'Komiic',
  sourceId: 'kc10482',
  sourceTags: <String>[
    '旧书店',
    '治愈',
    '慢阅读',
    '猫',
    '书与猫',
    '街角小店',
    '纸页',
    '午后',
    '温柔',
    '生活感',
    '周末'
  ],
  safe: true,
  motif: CoverMotif.cat,
  labels: <String>['旧书摊', '重读', '周末慢慢看'],
  note: '旧书摊那几页适合在雨停之前翻完；记得先看最后一篇。',
);

const ShareItem _rainyTrain = ShareItem(
  title: '雨夜慢车',
  author: '南屿',
  source: '在线收藏',
  tag: '短篇',
  sourceName: 'Pixiv',
  sourceId: '10482736',
  sourceTags: <String>[
    '雨夜',
    '电车',
    '安静',
    '末班车',
    '都市',
    '独处',
    '氛围感',
    '慢节奏',
    '窗外',
    '灯光',
    '回家路'
  ],
  safe: true,
  motif: CoverMotif.rain,
  labels: <String>['雨声', '慢节奏', '适合雨天的短篇'],
  note: '适合伴着雨声读，慢一点也没关系。',
);

const ShareItem _paperGarden = ShareItem(
  title: '纸上花园',
  author: '阿澄',
  source: '本地收藏',
  tag: '画集',
  sourceName: 'Pixiv',
  sourceId: '9827134',
  sourceTags: <String>[
    '水彩',
    '植物观察',
    '自然',
    '手绘',
    '插画',
    '画集',
    '花园',
    '色彩',
    '细节',
    '治愈',
    '纸感'
  ],
  safe: true,
  motif: CoverMotif.garden,
  labels: <String>['手绘', '植物', '想收藏的一页'],
  note: '画集里夹着两页手写索引，别跳过。',
);

const ShareItem _cloudPostman = ShareItem(
  title: '云上邮差',
  author: '迟夏',
  source: '探索发现',
  tag: '连载',
  sourceName: '禁漫',
  sourceId: 'jm1287310',
  sourceTags: <String>[
    '邮差',
    '云上世界',
    '暖色',
    '轻幻想',
    '书信',
    '天空',
    '旅人',
    '治愈',
    '短篇集',
    '温柔',
    '飞行'
  ],
  safe: true,
  motif: CoverMotif.postman,
  labels: <String>['轻幻想', '治愈', '睡前读刚刚好'],
);

const ShareItem _summerSoda = ShareItem(
  title: '夏日汽水',
  author: '半糖',
  source: '本地收藏',
  tag: '短篇',
  sourceName: 'E-Hentai',
  sizeLabel: '18.42MB',
  sourceTags: <String>[
    '夏日',
    '汽水',
    '校园',
    '清凉',
    '少年感',
    '蝉鸣',
    '甜度低',
    '短篇集',
    '青春',
    '黄昏',
    '小卖部'
  ],
  safe: true,
  motif: CoverMotif.soda,
  labels: <String>['夏天', '甜度低', '通勤读完的短篇'],
  note: '篇幅很短，通勤路上就能读完。',
);

const ShareItem _northTraveler = ShareItem(
  title: '北境旅人',
  author: '白川',
  source: '在线收藏',
  tag: '连载',
  sourceName: 'Komiic',
  sourceId: 'kc33912',
  sourceTags: <String>[
    '公路旅行',
    '雪原',
    '远行',
    '旅途',
    '风雪',
    '车窗',
    '孤独',
    '风景',
    '连载',
    '公路',
    '冬日'
  ],
  safe: true,
  motif: CoverMotif.traveler,
  labels: <String>['公路', '雪', '想在冬天重看'],
);

const ShareItem _afternoonBakery = ShareItem(
  title: '午后的面包店',
  author: '米盐',
  source: '本地收藏',
  tag: '短篇',
  sourceName: 'Pixiv',
  sourceId: '8112047',
  sourceTags: <String>[
    '面包店',
    '日常',
    '暖色',
    '烘焙',
    '香气',
    '街角',
    '治愈',
    '慢生活',
    '午后',
    '小镇',
    '短篇集'
  ],
  safe: true,
  motif: CoverMotif.bread,
  labels: <String>['暖', '日常', '闻得到面包香'],
);

const ShareItem _starryNight = ShareItem(
  title: '星星落下的夜晚',
  author: '南屿',
  source: '在线收藏',
  tag: '短篇',
  sourceName: 'Pixiv',
  sourceId: '11209385',
  sourceTags: <String>[
    '星空',
    '夜晚',
    '安静',
    '睡前',
    '屋顶',
    '星光',
    '夜风',
    '治愈',
    '独处',
    '温柔',
    '短篇集'
  ],
  safe: true,
  motif: CoverMotif.star,
  labels: <String>['睡前', '轻声', '看完会做个好梦'],
);

const ShareItem _seasidePost = ShareItem(
  title: '海边的邮局',
  author: '阿澄',
  source: '本地收藏',
  tag: '短篇',
  sourceName: 'E-Hentai',
  sizeLabel: '24.68MB',
  sourceTags: <String>[
    '海边',
    '邮局',
    '书信',
    '海风',
    '潮声',
    '来信',
    '夏天',
    '远方',
    '治愈',
    '蓝色',
    '短篇集'
  ],
  safe: true,
  motif: CoverMotif.sea,
  labels: <String>['海风', '来信', '读完想去海边'],
);

const ShareItem _oldRecord = ShareItem(
  title: '旧唱片店',
  author: '顾青',
  source: '本地收藏',
  tag: '短篇',
  sourceName: 'Komiic',
  sourceId: 'kc55108',
  sourceTags: <String>[
    '旧唱片',
    '音乐',
    '街区',
    'B 面',
    '黑胶',
    '复古',
    '午后',
    '小店',
    '慢节奏',
    '城市',
    '收藏向'
  ],
  safe: true,
  motif: CoverMotif.record,
  labels: <String>['B 面', '旧物', '下雨时听这一首'],
  note: '从 B 面开始听，会更容易进入。',
);

const ShareItem _windowsillPlant = ShareItem(
  title: '窗台上的盆栽',
  author: '米盐',
  source: '本地收藏',
  tag: '画集',
  sourceName: 'NHentai',
  sourceId: 'nh5012048',
  sourceTags: <String>[
    '窗台',
    '盆栽',
    '手绘',
    '植物',
    '绿色',
    '阳光',
    '日常',
    '治愈',
    '画集',
    '春天',
    '生活感'
  ],
  safe: true,
  motif: CoverMotif.plant,
  labels: <String>['阳台', '绿色', '春天之前'],
);

const ShareItem _alleyCat = ShareItem(
  title: '巷口的白猫',
  author: '林见鹿',
  source: '本地收藏',
  tag: '短篇',
  sourceName: 'Picacg',
  sizeLabel: '15.80MB',
  sourceTags: <String>[
    '白猫',
    '巷口',
    '太阳',
    '街角',
    '午后',
    '日常',
    '治愈',
    '猫',
    '散步',
    '邻里',
    '温柔'
  ],
  safe: true,
  motif: CoverMotif.cat,
  labels: <String>['街角', '午后', '晒太阳的猫'],
);

const ShareItem _rooftopWind = ShareItem(
  title: '天台上的风',
  author: '南屿',
  source: '在线收藏',
  tag: '短篇',
  sourceName: 'Komiic',
  sourceId: 'kc71044',
  sourceTags: <String>[
    '天台',
    '晚风',
    '晚霞',
    '城市',
    '傍晚',
    '独处',
    '天空',
    '慢节奏',
    '风景',
    '夏日',
    '治愈'
  ],
  safe: true,
  motif: CoverMotif.sky,
  labels: <String>['傍晚', '城市', '等一场晚风'],
);

// R18 条目（成人向；只以标签与文案氛围表达，不露骨）。

const ShareItem _moonBack = ShareItem(
  title: '月亮背面',
  author: '白川',
  source: '本地收藏',
  tag: '短篇',
  sourceName: 'NHentai',
  sourceId: 'nh4827190',
  sourceTags: <String>[
    '月夜',
    '独处',
    '强氛围',
    '深夜',
    '短篇集',
    '月色',
    '私密',
    '情绪浓',
    '夜读',
    '窗边',
    '慢热'
  ],
  safe: false,
  motif: CoverMotif.moon,
  labels: <String>['成人向', '午夜', '不宜白天读'],
);

const ShareItem _nightTrain = ShareItem(
  title: '晚班车第七节车厢',
  author: '南屿',
  source: '在线收藏',
  tag: '连载',
  sourceName: '禁漫',
  sourceId: 'jm1254780',
  sourceTags: <String>[
    '末班车',
    '都市夜晚',
    '车厢',
    '深夜',
    '暧昧氛围',
    '连载',
    '夜行',
    '车窗',
    '情绪浓',
    '私密',
    '限定'
  ],
  safe: false,
  motif: CoverMotif.train,
  labels: <String>['成人向', '暧昧', '末班车限定'],
  note: '末班车限定，建议留到深夜再读。',
);

const ShareItem _nightRain = ShareItem(
  title: '雨停之前别回去',
  author: '白川',
  source: '本地收藏',
  tag: '短篇',
  sourceName: '禁漫',
  sourceId: 'jm1249036',
  sourceTags: <String>[
    '雨夜',
    '不眠',
    '强氛围',
    '深夜',
    '短篇集',
    '雨声',
    '私密',
    '情绪浓',
    '窗边',
    '后劲',
    '回忆'
  ],
  safe: false,
  motif: CoverMotif.rain,
  labels: <String>['成人向', '后劲大', '重看会心软'],
);

const ShareItem _lastFerry = ShareItem(
  title: '最后一班渡轮',
  author: '南屿',
  source: '在线收藏',
  tag: '短篇',
  sourceName: 'NHentai',
  sourceId: 'nh4712065',
  sourceTags: <String>[
    '渡轮',
    '海雾',
    '远岸',
    '深夜',
    '离别氛围',
    '海边',
    '短篇集',
    '潮湿',
    '私密',
    '情绪浓',
    '慢慢释怀'
  ],
  safe: false,
  motif: CoverMotif.sea,
  labels: <String>['成人向', '离别', '海风很咸'],
);

const ShareItem _afterSunsetShop = ShareItem(
  title: '落日之后才开门的书店',
  author: '迟夏',
  source: '探索发现',
  tag: '短篇',
  sourceName: 'Pixiv',
  sourceId: '11892740',
  sourceTags: <String>[
    '日落',
    '书店',
    '转角',
    '夜色',
    '深夜',
    '短篇集',
    '暖灯',
    '都市',
    '私密',
    '情绪浓',
    '夜晚'
  ],
  safe: false,
  motif: CoverMotif.bookshop,
  labels: <String>['成人向', '夜色', '落日之后'],
);

const ShareItem _midnightStore = ShareItem(
  title: '午夜便利店',
  author: '米盐',
  source: '本地收藏',
  tag: '短篇',
  sourceName: '禁漫',
  sourceId: 'jm1261205',
  sourceTags: <String>[
    '便利店',
    '午夜',
    '暖灯',
    '深夜',
    '都市',
    '短篇集',
    '玻璃窗',
    '独处',
    '私密',
    '情绪浓',
    '夜行'
  ],
  safe: false,
  motif: CoverMotif.lamplight,
  labels: <String>['成人向', '深夜', '只开一盏灯'],
);

const ShareItem _inappropriateMoon = ShareItem(
  title: '月色不合时宜',
  author: '白川',
  source: '本地收藏',
  tag: '短篇',
  sourceName: 'Pixiv',
  sourceId: '11984713',
  sourceTags: <String>[
    '月色',
    '窗边',
    '夜深',
    '深夜',
    '短篇集',
    '城市',
    '私密',
    '情绪浓',
    '暧昧氛围',
    '月夜',
    '慢热'
  ],
  safe: false,
  motif: CoverMotif.moon,
  labels: <String>['成人向', '夜读', '月色太亮'],
);

const ShareItem _namelessRain = ShareItem(
  title: '与你无关的雨',
  author: '南屿',
  source: '在线收藏',
  tag: '短篇',
  sourceName: '禁漫',
  sourceId: 'jm1242817',
  sourceTags: <String>[
    '雨夜',
    '街灯',
    '不归人',
    '深夜',
    '都市',
    '短篇集',
    '夜班车',
    '潮湿',
    '私密',
    '情绪浓',
    '夜行'
  ],
  safe: false,
  motif: CoverMotif.rain,
  labels: <String>['成人向', '末班车', '雨声很吵'],
);

const ShareItem _lateBorrowCard = ShareItem(
  title: '深夜的借阅卡',
  author: '米盐',
  source: '本地收藏',
  tag: '短篇',
  sourceName: 'NHentai',
  sourceId: 'nh4638217',
  sourceTags: <String>[
    '借阅卡',
    '图书馆',
    '深夜',
    '纸页',
    '短篇集',
    '书香',
    '独处',
    '私密',
    '情绪浓',
    '夜读',
    '窗边'
  ],
  safe: false,
  motif: CoverMotif.letter,
  labels: <String>['成人向', '借阅', '没还回去'],
);

const ShareItem _meetAgainAtNight = ShareItem(
  title: '在深夜重新认识你',
  author: '迟夏',
  source: '探索发现',
  tag: '短篇',
  sourceName: 'Komiic',
  sourceId: 'kc88120',
  sourceTags: <String>[
    '再次遇见',
    '小巷',
    '夜风',
    '深夜',
    '重逢氛围',
    '短篇集',
    '城市',
    '私密',
    '情绪浓',
    '夜行',
    '暖光'
  ],
  safe: false,
  motif: CoverMotif.letter,
  labels: <String>['成人向', '重逢', '深夜的小巷'],
);

// ───────────────────────────── 发布者 ─────────────────────────────

const ShareAuthor _paperLantern = ShareAuthor(
  nickname: '纸灯',
  tint: AuthorTint.plum,
  signature: '在旧书摊前走不动路。',
  githubId: '10024731',
);

const ShareAuthor _eveningInbox = ShareAuthor(
  nickname: '晚风收件箱',
  tint: AuthorTint.lilac,
  signature: '把下班后的两小时留给漫画。',
  githubId: '10024817',
  isAdmin: true,
);

const ShareAuthor _nightBoat = ShareAuthor(
  nickname: '夜航船',
  tint: AuthorTint.ink,
  signature: '只在夜里整理书单。',
  githubId: '10025162',
);

const ShareAuthor _halfSugar = ShareAuthor(
  nickname: '半糖',
  tint: AuthorTint.clay,
  signature: '收集短篇，也收集汽水。',
  githubId: '10025904',
);

const ShareAuthor _mossPostman = ShareAuthor(
  nickname: '苔藓邮差',
  tint: AuthorTint.ink,
  signature: '城市缝隙观察员。',
  githubId: '10026388',
);

// ───────────────────────────── 清单 ─────────────────────────────

/// 广场数据源。顺序即默认展示顺序（大致按更新时间从新到旧）。
abstract final class SharePlazaMock {
  /// 当前登录用户（本地预览 mock）：与「晚风收件箱」同一人设、同一条 GitHub
  /// 身份；真实实现由 GitHub OAuth 玩家资料提供。当前 mock 设为管理员，
  /// 用于展示侧栏与用户页的管理员标识（其他 mock 作者均为普通用户）。
  static const ShareAuthor currentUser = _eveningInbox;

  /// 该清单作者是否就是当前登录用户（优先 GitHub 身份，缺省回退昵称）。
  static bool isCurrentUser(ShareAuthor author) {
    const ShareAuthor me = currentUser;
    return author.githubId.isNotEmpty && me.githubId.isNotEmpty
        ? author.githubId == me.githubId
        : author.nickname == me.nickname;
  }

  static final List<ShareList> lists = List<ShareList>.unmodifiable(
    <ShareList>[
      // 1 ── 昨天更新 · 仅 R18（R18 档首张，标签与封面即传达档位氛围）。
      ShareList(
        id: 'midnight-screening',
        title: '深夜放映室：五部成人向短片',
        description: '放映室的灯已经关了，只留银幕的光。五段不太长的故事，画面克制，情绪更浓。'
            '请确认你已经成年，再往下翻。',
        author: _nightBoat,
        updatedLabel: '昨天更新',
        tags: const <String>['深夜', '视频', 'C108', '后宫'],
        type: ShareListType.matureOnly,
        items: const <ShareItem>[
          _nightTrain,
          _inappropriateMoon,
          _afterSunsetShop,
          _nightRain,
          _lastFerry,
        ],
      ),

      // 2 ── 2 天前更新 · 全年龄（全年龄档首张）。
      ShareList(
        id: 'rainy-rereads',
        title: '雨天适合重读的六本旧书',
        description: '不赶进度的那种重读。泡一壶茶，把熟悉的故事再翻一遍，'
            '书页里会多出一点上次没看见的东西。',
        author: _paperLantern,
        updatedLabel: '2 天前更新',
        tags: const <String>[
          '慢阅读',
          '旧书摊',
          '雨天',
          'C108',
          '治愈',
          '日常',
          '奇幻',
        ],
        type: ShareListType.allAges,
        permission: ShareListPermission.public,
        items: const <ShareItem>[
          _catOldShop,
          _rainyTrain,
          _paperGarden,
          _cloudPostman,
          _summerSoda,
          _northTraveler,
        ],
      ),

      // 3 ── 3 天前更新 · 混合：全年龄档只展示前 4 条 safe。
      ShareList(
        id: 'late-night-pages',
        title: '只适合在深夜看的几本',
        description: '白天的书单太亮了。这几本适合关灯以后，留一盏小灯慢慢看。'
            '有几篇有些私密，我把它们留在了夜色里。',
        author: _nightBoat,
        updatedLabel: '3 天前更新',
        tags: const <String>['深夜', '情绪浓度高', '慎入', 'C109', '悬疑'],
        type: ShareListType.mixed,
        permission: ShareListPermission.semiPublic,
        items: const <ShareItem>[
          _rainyTrain,
          _starryNight,
          _oldRecord,
          _moonBack,
          _nightTrain,
          _afterSunsetShop,
        ],
      ),

      // 4 ── 3 天前更新 · 仅 R18。
      ShareList(
        id: 'last-car',
        title: '晚班车第七节车厢',
        description: '末班车总比白天多一节车厢。那里坐着没说出口的话、没发出去的消息，'
            '和几个只适合成年人读的夜晚。',
        author: _halfSugar,
        updatedLabel: '3 天前更新',
        tags: const <String>['都市', '暧昧', '限定', 'C109', '年上'],
        type: ShareListType.matureOnly,
        items: const <ShareItem>[
          _nightTrain,
          _namelessRain,
          _inappropriateMoon,
          _afterSunsetShop,
          _meetAgainAtNight,
        ],
      ),

      // 5 ── 4 天前更新 · 全年龄。
      ShareList(
        id: 'after-work-light',
        title: '下班以后，只想看一点轻轻的',
        description: '不用记住太多设定，随手翻开就能接上。通勤的最后两站，刚刚好读完一篇。',
        author: _eveningInbox,
        updatedLabel: '4 天前更新',
        tags: const <String>['下班后', '治愈', '短篇', '轻松', '日常甜宠', '职场'],
        type: ShareListType.allAges,
        items: const <ShareItem>[
          _afternoonBakery,
          _cloudPostman,
          _starryNight,
          _catOldShop,
          _seasidePost,
        ],
      ),

      // 6 ── 4 天前更新 · 全年龄。
      ShareList(
        id: 'book-fair-eight',
        title: '给第一次逛书展的你：八个小摊位',
        description: '第一次去书展，不用急着扫货。按这个顺序走，一圈下来刚好一个下午，'
            '也不会漏掉角落里的小摊。',
        author: _halfSugar,
        updatedLabel: '4 天前更新',
        tags: const <String>['书展', '慢慢逛', '周末', 'C109', '同人'],
        type: ShareListType.allAges,
        permission: ShareListPermission.public,
        items: const <ShareItem>[
          _northTraveler,
          _oldRecord,
          _paperGarden,
          _seasidePost,
          _summerSoda,
          _cloudPostman,
          _windowsillPlant,
          _starryNight,
        ],
      ),

      // 7 ── 5 天前更新 · 混合：全年龄档只展示前 3 条 safe。
      ShareList(
        id: 'goodbye-letters',
        title: '关于告别，我想推荐这些',
        description: '有些再见说不出口，就交给故事替你说。前面三篇适合白天读，'
            '后面两篇留到夜深了再看。',
        author: _eveningInbox,
        updatedLabel: '5 天前更新',
        tags: const <String>['告别', '慢慢释怀', '夜色', 'C109', '纯爱', '校园'],
        type: ShareListType.mixed,
        permission: ShareListPermission.semiPublic,
        items: const <ShareItem>[
          _starryNight,
          _seasidePost,
          _cloudPostman,
          _nightRain,
          _lastFerry,
        ],
      ),

      // 8 ── 5 天前更新 · 仅 R18。
      ShareList(
        id: 'insomnia-eight',
        title: '给失眠的人：午夜以后的八篇',
        description: '凌晨两点还醒着的话，就别硬睡了。挑一篇读，读完把手机扣在床头，'
            '剩下的交给梦。',
        author: _paperLantern,
        updatedLabel: '5 天前更新',
        tags: const <String>['失眠', '午夜', '慎入', 'C108', '悬疑'],
        type: ShareListType.matureOnly,
        items: const <ShareItem>[
          _moonBack,
          _nightTrain,
          _midnightStore,
          _nightRain,
          _namelessRain,
          _afterSunsetShop,
          _lateBorrowCard,
          _lastFerry,
        ],
      ),

      // 9 ── 上周更新 · 全年龄。
      ShareList(
        id: 'city-corners',
        title: '住在城市缝隙里的小东西',
        description: '不必走很远。下楼拐个弯，晒到太阳的窗台、巷口的猫和傍晚的风，'
            '都值得被认真记下来。',
        author: _mossPostman,
        updatedLabel: '上周更新',
        tags: const <String>['城市', '观察', '日常', 'C108', '治愈', '画集', '连载'],
        type: ShareListType.allAges,
        items: const <ShareItem>[
          _alleyCat,
          _windowsillPlant,
          _rooftopWind,
          _afternoonBakery,
          _oldRecord,
        ],
      ),

      // 10 ── 上周更新 · 全年龄。
      ShareList(
        id: 'train-stories',
        title: '火车上读完的五本小书',
        description: '窗外的风景会替你翻页。这几个故事都不长，正好够一段慢车的时间，读完不晕车。',
        author: _nightBoat,
        updatedLabel: '上周更新',
        tags: const <String>['旅途', '短篇集', '慢车', 'C109', '治愈', '奇幻'],
        type: ShareListType.allAges,
        items: const <ShareItem>[
          _rainyTrain,
          _northTraveler,
          _oldRecord,
          _cloudPostman,
          _seasidePost,
        ],
      ),
    ],
  );

  /// 某个档位能看到的全部清单（顺序即 mock 顺序）。
  ///
  /// 全年龄档：7 份（5 全年龄 + 2 混合，混合条目在展示时再过滤）；
  /// R18 档：全部 10 份。
  static List<ShareList> visibleOn(ShareShelf shelf) =>
      List<ShareList>.unmodifiable(
        lists.where((ShareList list) => list.isVisibleOn(shelf)),
      );

  /// 按 id 查找；找不到返回 null（展开状态/详情页用）。
  static ShareList? byId(String id) {
    for (final ShareList list in lists) {
      if (list.id == id) return list;
    }
    return null;
  }

  /// 清单详情浏览量（设计稿 mock；真实由服务端按详情访问累计/去重）。
  /// 与「阅读数」（清单内被读过的条目数）不是同一个指标。
  static const Map<String, int> listViewCounts = <String, int>{
    'midnight-screening': 1102,
    'rainy-rereads': 1286,
    'late-night-pages': 964,
    'last-car': 372,
    'after-work-light': 732,
    'book-fair-eight': 1548,
    'goodbye-letters': 621,
    'insomnia-eight': 455,
    'city-corners': 843,
    'train-stories': 486,
  };

  static int viewCountFor(String listId) => listViewCounts[listId] ?? 0;
}
