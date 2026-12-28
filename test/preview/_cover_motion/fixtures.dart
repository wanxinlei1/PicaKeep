/// 「封面显示动效」预览的夹具：**内存合成**封面 + 假卡片数据。
///
/// ## 为什么必须自己合成
///
/// 调研 03 §5.5 在本机实测过：`%APPDATA%` 下的应用数据目录只有库文件、
/// `download/` 里一张作品图都没有；`build/*.png` 是构建产物（`flutter clean`
/// 会清掉，且 `analysis_options.yaml:15` 已把 `build/**` 排除在源码之外）。
/// 所以预览**不能**依赖任何磁盘图片。
///
/// 这里用 `pubspec.yaml:78` 已声明的 `image: ^4.0.0`（不新增依赖）在内存里
/// 画渐变 + 条纹 + 光斑 + 暗角，编码成 PNG 字节，再包成 `MemoryImage`：
/// - 零文件依赖、零网络、`flutter clean` 无影响；
/// - 比例可精确控制（含 1:5 / 5:1 极端长条，验证瀑布流 `BoxFit.contain` 的留白）；
/// - 解码是真实的（不是纯色块占位），能看出「照片出现」的层次。
///
/// ## `MemoryImage` 必须缓存实例
///
/// `MemoryImage` 的 `==` 比的是 bytes 的**同一性**。若每次 build 都
/// `MemoryImage(bytes)`，`CoverDecodeTarget` 的 key 每帧都变 → 每帧重新解码。
/// 所以这里用 `late final` 列表只生成一次，对外只给同一批实例。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/painting.dart' show MemoryImage;
import 'package:image/image.dart' as img;

import 'package:picakeep/foundation/download_model.dart' show DownloadType;
import 'package:picakeep/foundation/local_library.dart'
    show LocalLibraryComicItem;
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show IllustLibraryEntry;

/// 一张合成封面的规格。
///
/// `width / height` 就是图自身比例；瀑布流条目直接用它当 `aspectRatio`，
/// 这样卡片的格子和图片同比例（`IllustCard` 用 `BoxFit.contain`，同比例下
/// 不留白，不同比例才留白 —— 两种都要能看到）。
class CoverFixtureSpec {
  const CoverFixtureSpec({
    required this.width,
    required this.height,
    required this.label,
    required this.paletteIndex,
  });

  final int width;
  final int height;

  /// 界面说明用的比例标注（如 `3:4`）。
  final String label;

  /// 取哪一组主题色。
  final int paletteIndex;

  double get aspectRatio => width / height;
}

/// 合成封面与假数据。
class CoverFixtures {
  CoverFixtures._();

  /// 全局唯一实例。首次访问时的构图成本只在主 isolate 启动阶段付一次。
  static final CoverFixtures instance = CoverFixtures._();

  /// 6 张规格：3 种常见比例 + 1 种横图 + 2 种极端长条。
  ///
  /// 极端长条是调研 02 §2.3 点名的边界：瀑布流用 `BoxFit.contain`
  /// （用户明确要求「比例完整显示」），1:5 的竖条在 2 列瀑布流里会非常高，
  /// 正好验证动效在极端高度下不会把布局带歪。
  static const List<CoverFixtureSpec> specs = <CoverFixtureSpec>[
    CoverFixtureSpec(
        width: 240, height: 320, label: '3:4', paletteIndex: 0),
    CoverFixtureSpec(
        width: 260, height: 260, label: '1:1', paletteIndex: 1),
    CoverFixtureSpec(
        width: 220, height: 330, label: '2:3', paletteIndex: 2),
    CoverFixtureSpec(
        width: 320, height: 240, label: '4:3', paletteIndex: 3),
    CoverFixtureSpec(
        width: 120, height: 600, label: '1:5', paletteIndex: 4),
    CoverFixtureSpec(
        width: 600, height: 120, label: '5:1', paletteIndex: 5),
  ];

  /// 生成好的 PNG 字节（6 张）。
  late final List<Uint8List> coverBytes = <Uint8List>[
    for (int i = 0; i < specs.length; i++) _synthesizeCoverPng(specs[i], i),
  ];

  /// 缓存的 `MemoryImage` 实例。**必须复用同一批实例**（见文件头注释）。
  late final List<MemoryImage> coverImages = <MemoryImage>[
    for (final Uint8List bytes in coverBytes) MemoryImage(bytes),
  ];

  /// 提前构图，避免首帧里做 PNG 编码（一屏 6-12 张同时首建时会更明显）。
  void warmUp() {
    coverImages.length;
  }

  /// 取第 [index] 张封面（自动回绕）。返回缓存实例，可直接塞进卡片。
  MemoryImage coverAt(int index) =>
      coverImages[index % coverImages.length];

  /// 取第 [index] 张封面的比例（瀑布流条目用）。
  double aspectRatioAt(int index) =>
      specs[index % specs.length].aspectRatio;
}

/// 已下载列表的假卡片数据。
///
/// 字段只需要 `DownloadedComicTile` 真正会渲染的那几项：
/// 标题 / 作者 / 来源角标 / 大小 / 标签。不进 db、不解析路径。
class ListCardFixture {
  const ListCardFixture({
    required this.name,
    required this.author,
    required this.type,
    required this.size,
    required this.tags,
    required this.coverIndex,
  });

  final String name;
  final String author;
  final String type;
  final String size;
  final List<String> tags;
  final int coverIndex;
}

/// 已下载列表的假数据（32 条：够滚 5 屏以上，且 32 = 4 列 × 8 行）。
///
/// 标题/作者/标签从固定池里轮换，**不随机**：同一页面每次重建的文案要一致，
/// 否则「重播」时用户会以为卡片内容也变了。
final List<ListCardFixture> listCardFixtures = _buildListCardFixtures();

List<ListCardFixture> _buildListCardFixtures() {
  const List<String> titles = <String>[
    '深海图书馆的午后',
    '薄荷色分镜集',
    '雨夜电车的第三站',
    '旧书页里的干花',
    '夏日祭的最后一盏灯',
    '玻璃温室与机械鸟',
    '雪国来信',
    '猫与打字机',
    '黎明前的天台',
    '纸飞机飞过的城市',
    '海边民宿的第七天',
    '月见草与银鱼',
    '秋刀鱼罐头的秘密',
    '虚线尽头的小镇',
  ];
  const List<String> authors = <String>[
    '青井ゆき',
    '南野あかり',
    '七濑しおり',
    '藤宫みなみ',
    '白间こはる',
  ];
  const List<String> typeLabels = <String>['JM', 'Pixiv', 'E-Hentai', 'HTML'];
  const List<String> sizeLabels = <String>[
    '12.4 MB',
    '86.1 MB',
    '240 MB',
    '3.2 MB',
    '128 MB',
  ];
  const List<List<String>> tagPool = <List<String>>[
    <String>['原创', '全彩', '短篇'],
    <String>['连载', '黑白', '同人'],
    <String>['插画集', '原创'],
    <String>['全彩', '长篇', '奇幻'],
    <String>['短篇', '日常', '治愈'],
    <String>['同人', '彩页'],
  ];
  return <ListCardFixture>[
    for (int i = 0; i < 32; i++)
      ListCardFixture(
        name: '${titles[i % titles.length]} ${i + 1}',
        author: authors[i % authors.length],
        type: typeLabels[i % typeLabels.length],
        size: sizeLabels[i % sizeLabels.length],
        tags: tagPool[i % tagPool.length],
        coverIndex: i % CoverFixtures.specs.length,
      ),
  ];
}

/// 图集「插画」瀑布流的假条目（22 条）。
///
/// 条目构造**不读 db**：`LocalLibraryComicItem` 的构造器只做字段赋值，
/// 它的 `createReadingPage` 不会被调用（这里只当纯数据载体）。
/// 比例覆盖 3:4 / 1:1 / 2:3 / 4:3 / 1:5 / 5:1 六档循环，
/// 让瀑布流出现明显的列高差 —— 这正是「错峰会不会歪」的观察对象。
final List<IllustLibraryEntry> illustFixtureEntries = _buildIllustFixtures();

List<IllustLibraryEntry> _buildIllustFixtures() {
  const List<String> titles = <String>[
    '雾中的信号塔',
    '橘子汽水与蝉鸣',
    '抬头看见的那片云',
    '深夜便利店的猫',
    '水母灯下的少女',
    '旧照片里的夏天',
    '纸上花园',
    '黄昏的电线杆',
    '透明的鱼缸',
    '齿轮与蒲公英',
    '雪落无声',
    '倒数第二颗星',
  ];
  const List<String> authors = <String>[
    '青井ゆき',
    '南野あかり',
    '七濑しおり',
  ];
  const List<List<String>> tagPool = <List<String>>[
    <String>['原创', '全彩'],
    <String>['插画', '风景'],
    <String>['人物', '日常'],
    <String>['原创'],
  ];
  const List<int> pageCounts = <int>[1, 3, 8, 2, 12, 1];
  return <IllustLibraryEntry>[
    for (int i = 0; i < 22; i++)
      _buildIllustEntry(
        index: i,
        title: '${titles[i % titles.length]} ${i + 1}',
        author: authors[i % authors.length],
        tags: tagPool[i % tagPool.length],
        pageCount: pageCounts[i % pageCounts.length],
        coverIndex: i % CoverFixtures.specs.length,
      ),
  ];
}

IllustLibraryEntry _buildIllustEntry({
  required int index,
  required String title,
  required String author,
  required List<String> tags,
  required int pageCount,
  required int coverIndex,
}) {
  final CoverFixtureSpec spec =
      CoverFixtures.specs[coverIndex % CoverFixtures.specs.length];
  final String originalId = 'pixiv${100000 + index}';
  final LocalLibraryComicItem item = LocalLibraryComicItem(
    itemId: 'local_download::pixiv::$originalId',
    originalId: originalId,
    // `pixiv` 是「图集-插画」视图认的来源类型（`local_library_illust_view.dart:181`）。
    type: DownloadType.pixiv,
    name: title,
    subTitle: author,
    tags: tags,
    sourceDisplayName: 'Pixiv',
    fileSystemPath: '/preview/cover-motion/$originalId',
    episodeFiles: const <int, List<String>>{},
    downloadedEps: const <int>[1],
    eps: const <String>['全部'],
    localCoverPath: null,
    localStorageExists: false,
    canDelete: false,
    aliases: <String>[originalId],
  );
  return IllustLibraryEntry(
    item: item,
    aspectRatio: spec.aspectRatio,
    tags: tags,
    width: spec.width,
    height: spec.height,
    pageCount: pageCount,
  );
}

// ───────────────────────────── 合成图 ─────────────────────────────

/// 6 组主题色（深色起点 → 浅色终点），偏「插画」而不是纯色块。
const List<((int, int, int), (int, int, int))> _palettes =
    <((int, int, int), (int, int, int))>[
  ((34, 62, 140), (156, 196, 246)), // 蓝：夜海 → 天光
  ((126, 44, 92), (244, 160, 186)), // 玫红：花火
  ((26, 92, 82), (150, 230, 200)), // 青绿：水母
  ((112, 62, 28), (246, 196, 138)), // 暖橙：黄昏
  ((52, 42, 112), (172, 152, 240)), // 紫：星空
  ((66, 70, 82), (214, 214, 224)), // 灰：雪
];

/// 在内存里画一张「像封面」的图并编码成 PNG。
///
/// 分层（从下到上）：对角双色渐变 → 斜纹 → 中央光斑 → 暗角 → 细噪点。
/// 全部用整数运算 + 一次 `setPixelRgba`，6 张合计约 50 万像素，启动时一次性
/// 完成（实测远低于一帧预算，不需要 isolate）。
Uint8List _synthesizeCoverPng(CoverFixtureSpec spec, int seed) {
  final img.Image image =
      img.Image(width: spec.width, height: spec.height, numChannels: 4);
  final ((int, int, int), (int, int, int)) palette =
      _palettes[spec.paletteIndex % _palettes.length];
  final int r0 = palette.$1.$1, g0 = palette.$1.$2, b0 = palette.$1.$3;
  final int r1 = palette.$2.$1, g1 = palette.$2.$2, b1 = palette.$2.$3;

  final double w = spec.width.toDouble();
  final double h = spec.height.toDouble();
  final double cx = w * (0.34 + 0.08 * (seed % 3));
  final double cy = h * (0.38 + 0.06 * (seed % 2));

  // 线性同余，避免每次预览噪点不一样（同一 seed → 同一张图）。
  int lcg = 0x9E3779B9 ^ (seed * 7919 + spec.width);
  double nextNoise() {
    lcg = (lcg * 1103515245 + 12345) & 0x7FFFFFFF;
    return (lcg % 1000) / 1000.0;
  }

  for (int y = 0; y < spec.height; y++) {
    for (int x = 0; x < spec.width; x++) {
      final double nx = x / w;
      final double ny = y / h;

      // 1) 对角双色渐变（横向与纵向都参与，竖向权重更高 —— 竖图看起来更自然）。
      final double gradient = (nx * 0.42 + ny * 0.58).clamp(0.0, 1.0);
      double r = r0 + (r1 - r0) * gradient;
      double g = g0 + (g1 - g0) * gradient;
      double b = b0 + (b1 - b0) * gradient;

      // 2) 斜纹：让平面有「画面内容」，而不是一块渐变。
      final double stripe = math.sin((x * 0.55 + y * 1.35) * 0.055 + seed);
      final double stripeAmp = 7 + 4 * math.sin(ny * math.pi);
      r += stripe * stripeAmp;
      g += stripe * stripeAmp;
      b += stripe * stripeAmp;

      // 3) 中央光斑：模拟「画面上有一块亮部」。
      final double dx = (x - cx) / w;
      final double dy = (y - cy) / h;
      final double dist = math.sqrt(dx * dx + dy * dy) * 2.4;
      if (dist < 1) {
        final double glow = (1 - dist) * (1 - dist) * 46;
        r += glow;
        g += glow * 0.94;
        b += glow * 0.86;
      }

      // 4) 暗角：四角压暗，图片边界更清楚。
      final double vx = nx - 0.5;
      final double vy = ny - 0.5;
      final double vignette = 1 - 0.34 * (vx * vx + vy * vy) * 2.6;
      r *= vignette;
      g *= vignette;
      b *= vignette;

      // 5) 细噪点：避免 PNG 压缩后出现大面积色带。
      final double noise = (nextNoise() - 0.5) * 7;
      r += noise;
      g += noise;
      b += noise;

      image.setPixelRgba(
        x,
        y,
        r.clamp(0, 255).round(),
        g.clamp(0, 255).round(),
        b.clamp(0, 255).round(),
        255,
      );
    }
  }
  return img.encodePng(image);
}
