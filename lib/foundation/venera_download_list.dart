// venera 导入时的「已下载清单」认领。
//
// 本文件只做**按名字认出收藏夹**与**读出它的条目引用**两件事：不落库、不做
// 匹配、不碰下载目录。匹配阶段（89 号计划 T6/T7）拿到 [VeneraDownloadListClaim]
// 自己决定怎么用。
//
// 「手动选择收藏夹」的轻量数据、SharedPreferences 存取与线索索引（89 §14.14）
// 已拆到 `venera_manual_download_list.dart`：本文件只保留认领语义，不依赖
// prefs / 匹配库 / 收藏夹线索。
//
// 为什么需要这条通道，见下方 [veneraDownloadListFolderName] 的注释。
import 'package:picakeep/foundation/user_data_transfer_venera.dart';

/// venera 导入时用作「已下载清单」的收藏夹名。
///
/// 为什么要一个固定名字：venera 的已下载记录存在它自己的 `local.db` 里（`comics`
/// 表，字段是 `downloadedChapters` / `created_at` 这一套），和本仓 `download` 表
/// 结构完全不同（60 号调研 §D1），无法直接映射。与其逆向反序列化它的下载库，
/// 不如让用户在 venera 里把「已下载」页全选塞进一个指定名字的本地收藏夹，导入时
/// 按名字认领——省掉了整个 `local.db` 反序列化，也让用户看得见、可核对。
///
/// 名字安全性（已核实，来源 89 号计划 §2）：11 字符 < venera 的 50 字符上限；
/// 不含引号、分号、控制字符。venera 是直接把名字拼进
/// `create table "$name"(...)` 的（`venera/lib/foundation/favorites.dart:523`），
/// 这个名字不会破坏它的 SQL，也不会被它拒绝。
const String veneraDownloadListFolderName = 'PicaKeep-已下载';

/// 「已下载清单」的认领结果状态。
///
/// 为什么放在本文件而不是结果模型所在的 `user_data_transfer.dart`：
/// 导入执行层（`venera_import_service.dart`）不能 import `user_data_transfer.dart`
/// （会形成循环依赖），但它必须产出这个状态。把枚举放在两边都能依赖的中立
/// 文件里，就只有一份定义，不需要「内部枚举 → 对外枚举」的映射，也不会出现
/// 两处状态机各自演进后对不上的情况。
enum VeneraDownloadListOutcome {
  /// 引导里选了「跳过」，未检查。静默，不产生 detail/warning。
  skipped,

  /// 模式是「只要数据」，没有文件要处理，未检查。
  notApplicable,

  /// 找到并认领了 N 条（N 可能为 0：夹存在但为空，另有 warning 说明）。
  matched,

  /// 该找但没找到（名字不对 / 用户没建）。导入未被中断。
  missing,
}

/// 判断收藏夹名是否是「已下载清单」；是则返回该夹在 [folderNames] 里的原名。
///
/// 匹配规则（三条，缺一不可）：
/// - **大小写不敏感**：venera 的收藏夹名即 SQLite 表名，而 SQLite 标识符默认
///   不区分大小写，用户手打进 `PICAKEEP-已下载` 在 venera 里同样能建出来，
///   这里必须跟着放宽，否则「建成功了却认不出」。
/// - **去首尾空白**：用户是从引导页复制粘贴的，手机输入法常带尾随空格；venera
///   自己存的是原文（不过滤空格），所以只能在这一侧归一。
/// - **不做任何近似匹配**：`PicaKeep已下载`（少横杠）、`PicaKeep-已下载2`、
///   全角横杠都必须判为不匹配。认错夹的代价是把它的一堆普通收藏当成「已下载」
///   去迁移文件，宁可让用户重建——所以这里刻意不 trim 内部空白、不做模糊比对。
///
/// 为什么要 return **原名** 而不是 bool：`allowFolders` 这类集合是按 venera
/// 的原始名字查的，调用方必须拿原文去查表（见 [readVeneraDownloadListEntries]）。
/// 同一个包理论上不会有两个只差大小写的夹（同名在 venera 侧就建不出来），
/// 真出现了取第一个，保证结果确定。
String? findVeneraDownloadListFolder(Iterable<String> folderNames) {
  for (final raw in folderNames) {
    if (_isDownloadListName(raw)) return raw;
  }
  return null;
}

/// 名字归一后的相等判断：去首尾空白 + 大小写不敏感。
///
/// 与 [findVeneraDownloadListFolder] 共用，避免两处规则各写一遍随后漂移。
bool _isDownloadListName(String raw) {
  final normalized = _normalizeFolderName(raw);
  return normalized.isNotEmpty &&
      normalized == _normalizeFolderName(veneraDownloadListFolderName);
}

/// 归一：只做首尾空白裁剪与大小写折叠。
///
/// 用 `toLowerCase` 而不是 `toUpperCase`：两者对 ASCII 等价，但 `toLowerCase`
/// 不会对土耳其语 `İ` 之类的字符产生长度膨胀，比较更可预测。
String _normalizeFolderName(String raw) => raw.trim().toLowerCase();

/// 包内某个收藏夹里的一条条目，用 venera 侧的 `(id, type)` 复合标识。
///
/// 为什么不直接复用 [VeneraFavoriteItem]：认领只需要**身份**，不需要书名、
/// 作者、封面这些字段；匹配阶段要拿它去包外（下载目录、在线源）找对应记录，
/// 一个不可变的轻量引用比拖着一整个条目更不容易被误用成「这就是最终数据」。
/// 同时它也告诉调用方：这条来自**哪个夹**（[folderName]，venera 原文），
/// 匹配阶段据此把「已下载清单」与用户的普通收藏夹区分开。
class VeneraFavoriteEntryRef {
  /// venera 侧的作品 id（即收藏表的主键之一）。
  final String id;

  /// venera 侧的 `type` 列**原值**，不映射成本仓 type。
  ///
  /// 保留原值是为了让匹配阶段能重新走一遍 `mapVeneraFavoriteType`，并按需读取
  /// `VeneraPackage.sourceKeys`：映射依赖整个包的源清单，在认领阶段就定死
  /// 反而会把「包内类型映射」这一职责重复实现。
  final int type;

  /// 这条条目所属收藏夹的 venera 原名（未归一）。
  final String folderName;

  const VeneraFavoriteEntryRef({
    required this.id,
    required this.type,
    required this.folderName,
  });

  /// `(id, type)` 相等即同一条：venera 收藏表的主键是 `(id, type)`，
  /// 同一个 id 在不同源上可以各存在一条，只看 id 会误合并。
  @override
  bool operator ==(Object other) =>
      other is VeneraFavoriteEntryRef &&
      other.id == id &&
      other.type == type;

  /// 与 [==] 一致：**不含** [folderName]，让「同一个夹被读两次」自动去重。
  @override
  int get hashCode => Object.hash(id, type);

  @override
  String toString() => 'VeneraFavoriteEntryRef($id, type=$type, '
      'folder=$folderName)';
}

/// 一次认领的结果：认到了哪个夹、夹里有哪些条目。
///
/// 用对象而不是裸 `Set`：调用方几乎总需要知道「认到的是哪个名」（UI 要显示、
/// 匹配阶段要排除这个夹本身不被当成普通收藏再导一遍），把名字和条目绑在一起
/// 就不用在两层之间来回传两个参数、也不会配错。
class VeneraDownloadListClaim {
  /// 命中的夹名，是包里的**原名**（不是 [veneraDownloadListFolderName]）。
  final String folderName;

  /// 夹内条目，按 venera 的 `display_order` 升序（解码层已排好，这里保持）。
  final List<VeneraFavoriteEntryRef> entries;

  const VeneraDownloadListClaim({
    required this.folderName,
    required this.entries,
  });

  int get entryCount => entries.length;
}

/// 在包里按名字找「已下载清单」，找到了就返回它的条目；找不到返回 null。
///
/// [folderName] 必须是包里的**原名**（例如 [findVeneraDownloadListFolder] 的
/// 返回值）。之所以不在这里再收一个「宽松匹配」，是因为「找」与「取」是两件事：
/// 前者决定结果状态（找到 / 缺失），后者只按身份取数，职责分开后调用方不会因为
/// 传了个归一过的名字而静默取到空。
///
/// 找到但夹是空的（用户建了夹却没往里放东西）时返回 [VeneraDownloadListClaim]
/// 且 `entries` 为空——这**不是**「缺失」：名字对了，问题在用户那一步没做完，
/// 提示文案应当不同。
///
/// ⚠️ 返回的是**包内**的引用，此时还没有和本仓既有收藏做任何比对、也没有去重
/// 之外的校验；匹配阶段先跑一遍 `mapVeneraFavoriteType` 过滤掉无法识别来源的
/// 条目（与 venera 导入收藏夹时同一口径）。
VeneraDownloadListClaim? readVeneraDownloadListEntries(
  VeneraPackage pkg,
  String folderName,
) {
  for (final folder in pkg.folders) {
    if (folder.name != folderName) continue;
    return VeneraDownloadListClaim(
      folderName: folder.name,
      entries: <VeneraFavoriteEntryRef>[
        for (final item in folder.items)
          VeneraFavoriteEntryRef(
            id: item.id,
            type: item.type,
            folderName: folder.name,
          ),
      ],
    );
  }
  return null;
}

/// 不查包、直接按「引导是否选了有下载 + 导入模式是否要处理文件」决定是否认领。
///
/// 判定表（89 号计划 §3.1 + 本任务 §4.2 的语义表）：
///
/// | 引导 | 模式 | 结果 |
/// |---|---|---|
/// | 跳过 | 任意 | 不检查（静默）[VeneraDownloadListOutcome.skipped] |
/// | 我有下载 | 只要数据 | 不检查 [VeneraDownloadListOutcome.notApplicable] |
/// | 我有下载 | 文件也要 | 检查：找到 → [VeneraDownloadListOutcome.matched] / 没找到 → [VeneraDownloadListOutcome.missing] |
///
/// 之所以把这条判定做成**纯函数**并放在这里（而不是散在 UI 或执行层里 if）：
/// 它是语义的一部分，且只允许一处口径——UI 与导入执行层若各写一遍，迟早会出现
/// 「引导说没下载、导入却提示没找到」这种自相矛盾的组合。纯函数也意味着四个
/// 分支都能用最简单的单测钉死，不必为了测一个名字比对去拼真实 zip。
VeneraDownloadListDecision decideVeneraDownloadListClaim(
  Iterable<String> folderNames, {
  required bool guideSaidHasDownloadList,
  required bool modeProcessesDownloads,
}) {
  // 「跳过」与「只要数据」都静默：不检查、不提示。静默是硬要求——引导里明确
  // 说了跳过，导入结束再提一句「没找到」属于噪音。
  if (!guideSaidHasDownloadList) {
    return const VeneraDownloadListDecision(
      outcome: VeneraDownloadListOutcome.skipped,
    );
  }
  if (!modeProcessesDownloads) {
    return const VeneraDownloadListDecision(
      outcome: VeneraDownloadListOutcome.notApplicable,
    );
  }
  final folderName = findVeneraDownloadListFolder(folderNames);
  if (folderName == null) {
    // 不中断导入，只标记缺失；调用方（UI）据此提示。
    return const VeneraDownloadListDecision(
      outcome: VeneraDownloadListOutcome.missing,
    );
  }
  return VeneraDownloadListDecision(
    outcome: VeneraDownloadListOutcome.matched,
    folderName: folderName,
  );
}

/// [decideVeneraDownloadListClaim] 的结果。
///
/// 把「状态」与「命中的原名」绑在一起返回：调用方拿到 missing 时不该再自己去
/// 遍历一遍找名字；拿到 matched 时也必须有原名才能去
/// [readVeneraDownloadListEntries] 取条目（该函数按原文匹配，见其注释）。
class VeneraDownloadListDecision {
  const VeneraDownloadListDecision({required this.outcome, this.folderName});

  final VeneraDownloadListOutcome outcome;

  /// 命中的夹名（venera 原名）；只有 [VeneraDownloadListOutcome.matched]
  /// 时非 null。
  final String? folderName;
}
