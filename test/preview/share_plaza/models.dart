/// 分享清单广场 · 纯数据模型与档位可见性规则。
///
/// 这一层不依赖 appdata / 数据库 / 网络，也不认识任何 Widget；UI 只通过
/// [ShareList.isVisibleOn]、[ShareList.visibleItems] 这些谓词决定「哪一档
/// 能看到什么」，保证全年龄档不泄露任何 R18 条目、封面或隐藏条数。
///
/// 工程类型 `1/2/3` 只作为 [ShareListType.code] 留给未来接口对接，
/// 界面上一律使用中文文案，不出现工程编号。
library;

import 'package:flutter/foundation.dart';

/// 浏览档位：全年龄 / R18。
enum ShareShelf {
  allAges('全年龄'),
  r18('R18');

  const ShareShelf(this.label);

  final String label;
}

/// 清单发布类型：
/// * [allAges] —— 全年龄清单，两档都全部展示；
/// * [mixed] —— 混合清单：全年龄档只展示 [ShareItem.safe] 条目并自动筛选，
///   R18 档展示全部；
/// * [matureOnly] —— 仅 R18 档可见，全年龄档连清单本身都不出现。
enum ShareListType {
  allAges(1, '全年龄'),
  mixed(2, '部分可见'),
  matureOnly(3, 'R18'),

  /// 第 4 状态：不显示（管理员下架 / 整改）。工程参数值固定为 4。
  /// 内容类型仍保留在原清单上，实际展示状态由 [ModerationStore] 的
  /// 下架（不显示）记录决定；见 `effectiveTypeFor`。
  hidden(4, '不显示');

  const ShareListType(this.code, this.label);

  /// 未来与后端字段对接用；UI 不展示这个编号。
  final int code;

  final String label;
}

/// 清单权限：决定其他人能对这份清单做什么。
///
/// * [public] 公共：谁都可以编辑和添加，改动直接生效；
/// * [semiPublic] 半公共：谁都可以提交编辑和添加，但需要作者确认；
/// * [private] 仅自己：只有作者能编辑和添加，其他人只能查看。
enum ShareListPermission { public, semiPublic, private }

extension ShareListPermissionX on ShareListPermission {
  String get label => switch (this) {
        ShareListPermission.public => '公共',
        ShareListPermission.semiPublic => '半公共',
        ShareListPermission.private => '仅自己',
      };

  String get helper => switch (this) {
        ShareListPermission.public => '公共 · 谁都可以编辑和添加作品；改动直接生效，不需要经过你确认。',
        ShareListPermission.semiPublic => '半公共 · 谁都可以提交编辑和添加；需要经过发布者确认后才会生效。',
        ShareListPermission.private => '仅自己 · 只有你可以编辑和添加；其他人只能查看这份清单。',
      };

  /// 详情页权限行的短说明。
  String get detailHint => switch (this) {
        ShareListPermission.public => '谁都可以编辑和添加',
        ShareListPermission.semiPublic => '需要经过发布者确认',
        ShareListPermission.private => '只有你可以编辑和添加',
      };

  /// 是否允许他人参与编辑（公共 / 半公共）；仅自己为 false。
  bool get isCollaborative => this != ShareListPermission.private;
}

/// 默认权限：新建 / 未标注权限的清单先保护为仅自己。
const ShareListPermission editorDefaultListPermission =
    ShareListPermission.private;

/// 示意封面的纹样类型。真正的绘制在 `widgets/cover_art.dart`，这里只存语义。
enum CoverMotif {
  cat,
  rain,
  star,
  soda,
  garden,
  postman,
  traveler,
  record,
  plant,
  bread,
  sea,
  moon,
  train,
  bookshop,
  letter,
  lamplight,
  sky,
}

/// 作者头像的色调；在 UI 层映射为 ColorScheme 的容器色 + on 色。
enum AuthorTint { plum, lilac, clay, ink }

/// 清单发布者。头像不用图片：圆形底 + 昵称首字，底色由 [tint] 决定。
@immutable
class ShareAuthor {
  const ShareAuthor({
    required this.nickname,
    required this.tint,
    this.signature = '',
    this.githubId = '',
    this.isAdmin = false,
  });

  final String nickname;
  final AuthorTint tint;

  /// 个人签名，展示在清单详情 Hero 作者行下方与用户主页（可为空）。
  final String signature;

  /// GitHub 数字 ID（字符串形式，用于展示与跨页面识别同一用户；空 = 未提供）。
  final String githubId;

  /// 管理员身份标识；真实实现由服务端角色决定，普通用户为 false。
  final bool isAdmin;
}

/// 清单里的一条漫画条目。
@immutable
class ShareItem {
  const ShareItem({
    required this.title,
    required this.author,
    required this.source,
    required this.tag,
    required this.safe,
    required this.motif,
    this.sourceName = '',
    this.sourceId,
    this.sizeLabel,
    this.sourceTags = const <String>[],
    this.labels = const <String>[],
    this.note = '',
  });

  /// 虚构的作品名。
  final String title;

  /// 虚构的作品作者笔名。
  final String author;

  /// 收藏来源（本地收藏 / 在线收藏 / 探索发现）。
  final String source;

  /// 内容类别：短篇 / 连载 / 画集 / 随笔。
  final String tag;

  /// 来源站显示名（禁漫 / NHentai / Pixiv / Komiic / E-Hentai 等）。
  ///
  /// 卡片右下角的来源 badge、详情 sheet 的来源信息都用它；与 [source]
  /// （收藏来源：本地收藏 / 在线收藏 / 探索发现）不是同一个概念。
  final String sourceName;

  /// 有意义的来源 ID；只有 JM / NH / Pixiv / Komiic 四类源提供。
  ///
  /// 卡片左下角优先显示它；其余源没有有意义 ID，改用 [sizeLabel]。
  /// 真实接入时由真实条目提供；不参与安全分级与可见性判断。
  final String? sourceId;

  /// 没有有意义来源 ID 时，卡片左下角显示的大小（如 `60.01MB`）。
  final String? sizeLabel;

  /// 来源 / 作品本身的标签（只读）。
  ///
  /// 与 [labels]（发布者自定义标签）分开存放；仅用于展示，不能参与
  /// 安全过滤或可见性判定。
  final List<String> sourceTags;

  /// 是否属于全年龄档可展示的内容。全年龄档只展示 safe 条目。
  final bool safe;

  /// 自绘示意封面的纹样。
  final CoverMotif motif;

  /// 发布者给这条条目写的自定义标签（短语，不是类别）。
  final List<String> labels;

  /// 发布者写给所有访客的公开备注（可为空）。
  ///
  /// 只出现在条目详情 sheet；不承载任何被当前档位隐藏的信息。
  final String note;
}

/// 一份分享清单。
@immutable
class ShareList {
  ShareList({
    required this.id,
    required this.title,
    required this.description,
    required this.author,
    required this.updatedLabel,
    required List<String> tags,
    required List<ShareItem> items,
    required this.type,
    this.permission = ShareListPermission.private,
  })  : tags = List<String>.unmodifiable(tags),
        items = List<ShareItem>.unmodifiable(items);

  /// 稳定身份，列表 key / 展开状态 / 路由都以它为准。
  final String id;

  final String title;
  final String description;
  final ShareAuthor author;

  /// 例如「2 天前更新」。真实项目里由时间计算，这里由 mock 直接给。
  final String updatedLabel;

  /// 清单自定义标签（不带 #）。
  final List<String> tags;

  final List<ShareItem> items;
  final ShareListType type;

  /// 其他人对这份清单的编辑 / 添加权限；默认仅自己。
  final ShareListPermission permission;

  int get totalCount => items.length;

  /// 全年龄条目数。全年龄档只允许显示这个数，而不是 [totalCount]。
  int get safeCount => items.where((ShareItem item) => item.safe).length;

  /// 这份清单是否出现在 [shelf] 档。
  bool isVisibleOn(ShareShelf shelf) =>
      type != ShareListType.hidden &&
      (shelf == ShareShelf.r18 || type != ShareListType.matureOnly);

  /// [shelf] 档能看到的条目，顺序与数据一致。
  ///
  /// R18 档：全部条目；全年龄档：只保留 safe 条目。全年龄档返回的列表
  /// 不包含任何 R18 条目，叠片封面也只会从这份结果里取，杜绝「露封面」。
  List<ShareItem> visibleItems(ShareShelf shelf) {
    if (shelf == ShareShelf.r18) return items;
    return List<ShareItem>.unmodifiable(
      items.where((ShareItem item) => item.safe),
    );
  }

  /// [shelf] 档可见的条目数（即 UI 上允许显示的条数）。
  int visibleCount(ShareShelf shelf) =>
      shelf == ShareShelf.r18 ? totalCount : safeCount;

  /// 全年龄档下的混合清单会被自动筛选；用于卡片/详情里的轻说明。
  bool isFilteredOn(ShareShelf shelf) =>
      shelf == ShareShelf.allAges && type == ShareListType.mixed;

  /// 卡片与详情共用的档位徽标文案。
  ///
  /// 全年龄档的混合清单只说「已筛选」，不出现任何被隐藏条目的数量；
  /// R18 档的混合清单说「含 R18 条目」；仅 R18 清单说「R18」。
  String badgeLabel(ShareShelf shelf) {
    if (type == ShareListType.hidden) return '不显示';
    if (shelf == ShareShelf.r18) {
      switch (type) {
        case ShareListType.allAges:
          return '全年龄';
        case ShareListType.mixed:
          return '含 R18 条目';
        case ShareListType.matureOnly:
          return 'R18';
        case ShareListType.hidden:
          return '不显示';
      }
    }
    switch (type) {
      case ShareListType.allAges:
        return '全年龄';
      case ShareListType.mixed:
        return '已筛选';
      case ShareListType.matureOnly:
        // 仅 R18 清单本就不该出现在全年龄档；兜底文案也保持同一口径。
        return 'R18';
      case ShareListType.hidden:
        return '不显示';
    }
  }

  /// 是否需要在展开内页 / 详情里提示「本档只展示全年龄条目」。
  bool needsFilterNote(ShareShelf shelf) => isFilteredOn(shelf);
}
