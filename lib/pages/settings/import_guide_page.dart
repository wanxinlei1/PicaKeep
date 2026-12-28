/// 通用导入指引页（70 号计划）。
///
/// ## 这个页面在解决什么
///
/// 设置页里「导入用户数据」只有一个文件选择框：用户不知道原项目怎么导出、
/// 原项目的 `.picadata` 与 venera 的 `.venera` 有什么区别、已经下载的漫画要不要
/// 一起处理。本页把这件事组织成一条整页分步引导：
///
/// ```text
/// 0 欢迎 → 1 选导入类型 → 2 选数据包
///   ├─ 原项目：3 有没有旧已下载 →（有）4 去设置本应用下载目录
///   └─ venera：3 有没有在 venera 里存过漫画（89 §3）
///                ├─ 有 → 4 建「PicaKeep-已下载」收藏夹（可复制名字）
///                └─ 没有，跳过
///                → 5 仅导入数据 / 连同下载目录
///                →（连同）6 venera 下载根 → 7 本应用下载目录
/// → 8 执行中 → 9 结果
/// ```
///
/// 可见步骤由 [_ImportGuidePageState._visibleSteps] 依当前选择动态生成（不做
/// 固定下标判断），各路径的步骤序列见 [_ImportGuidePageState._visibleSteps]。
/// 89 §14.14 起 venera 分支在 [packageFile] 与 [veneraMode] 之间多了
/// 步骤 3「有没有在 venera 里存过漫画？」与步骤 4「建已下载清单收藏夹」。
///
/// ## 「执行中」「结果」为什么不用 [GuidePageScaffold] 渲染
///
/// 骨架的返回按钮只在 `onFinish` 提交期间禁用，无法表达「导入执行中整屏不可
/// 返回」；结果页也只需要一个「完成」。因此这两步各自换成独立的整页 [Scaffold]：
/// 执行中那页用 `PopScope(canPop: false)` 锁住系统返回，结果页只保留完成按钮。
/// 选择阶段的步骤数、圆点、导航仍全部交给骨架。
///
/// ## 完成语义
///
/// 不写 `settings[223]`、不 `App.offAll`：这是**普通路由**（可反复重看），
/// 结果页按「完成」后 `Navigator.pop()` 回设置页。首步返回直接 pop（不弹
/// 「退出引导？」确认）—— 本页是用户主动进来查看操作的，没有会被覆盖的
/// 在线数据，退出成本只是重进。
///
/// ## 为什么本文件反向 import `settings_page.dart`
///
/// [DownloadDirectoryGuidePage]、`applyDownloadRootFromGuide`、
/// `browseDownloadDirectory`、`openInternalDirectoryBrowser` 都是
/// `settings_page.dart` 的 part 符号，Dart **不能** import 单个 part 文件，只能
/// 经由库根拿。而设置页入口又已经 import 本文件 → 两个库互相 import。Dart
/// 允许库级循环 import，本文件没有跨库的顶层初始化依赖，分析器也不会因此报错。
/// 之所以没有把本页也做成 part：part 声明要改 `settings_page.dart` 的 part
/// 列表，超出本任务的允许修改范围；入口任务也已按独立库接好线。若以后要消掉
/// 循环，正确方向是把「应用下载目录」「内置浏览器」下沉到独立小库，而不是继续
/// 加反向依赖。
///
/// ## 测试注入
///
/// 所有真实 IO（文件/目录选择、两种导入、venera 解码、暂存库构建、应用下载
/// 目录）都收敛成可空构造参数：生产全部为空走真实实现，widget 测试注入替身
/// 即可在桌面上覆盖四条路径，不会真的写用户数据。
library;

import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/guide_page_scaffold.dart';
import 'package:picakeep/foundation/app.dart' show App;
import 'package:picakeep/foundation/network_reachability.dart'
    show defaultNetworkReachabilityProbe, runNetworkReachabilityGate;
import 'package:picakeep/foundation/user_data_transfer.dart'
    show UserDataTransfer, UserDataTransferResult, downloadDirectorySettingIndex;
import 'package:picakeep/foundation/user_data_transfer_venera.dart'
    show VeneraPackage, decodeVeneraPackage;
import 'package:picakeep/foundation/venera_download_list.dart'
    show VeneraDownloadListOutcome, veneraDownloadListFolderName;
import 'package:picakeep/foundation/venera_manual_download_list.dart'
    show
        VeneraDownloadListFolderOption,
        VeneraManualDownloadListSelection,
        clearVeneraManualDownloadListSelection,
        loadVeneraManualDownloadListSelection,
        saveVeneraManualDownloadListSelection,
        veneraManualDownloadListSourcePackage;
import 'package:picakeep/foundation/venera_match_store.dart'
    show VeneraMatchStore, normalizeVeneraMatchRoot;
import 'package:picakeep/foundation/venera_match_precheck.dart'
    show VeneraMatchPrecheckProbe;
import 'package:picakeep/foundation/venera_match_runner.dart'
    show VeneraMatchRunner;
import 'package:picakeep/foundation/venera_import_marker.dart'
    show kVeneraStagingRootPrefsKey;
import 'package:picakeep/foundation/venera_import_matcher.dart'
    show VeneraCoveredItem, buildVeneraCoverageIndex;
import 'package:picakeep/foundation/venera_import_staging.dart'
    show VeneraImportStaging, VeneraStagingResult;
import 'package:picakeep/foundation/venera_match_sync.dart'
    show VeneraMatchSyncer;
import 'package:picakeep/foundation/venera_move_controller.dart'
    show VeneraMoveController;
import 'package:picakeep/foundation/no_media_guard.dart'
    show ensureNoMediaInRootSync;
import 'package:picakeep/pages/venera_import_management_page.dart'
    show VeneraImportManagementPage, showVeneraDownloadListFolderPicker;
import 'package:picakeep/pages/venera_move_progress_page.dart'
    show VeneraMoveProgressPage;
import 'package:picakeep/pages/settings/venera_post_import_page.dart'
    show
        VeneraPostImportFolderPicker,
        VeneraPostImportPage,
        VeneraPostImportUpdateRunner;
import 'package:picakeep/pages/settings/settings_page.dart'
    show
        DirectoryBrowserPurpose,
        DownloadDirectoryGuidePage,
        UserDataImportMode,
        applyDownloadRootFromGuide,
        browseDownloadDirectory,
        openInternalDirectoryBrowser,
        resolveUserDataImportMode;
import 'package:picakeep/tools/translations.dart';

/// 要导入的数据包类型。
enum ImportPackageKind {
  /// 原项目 PicaComic / 本应用导出的 `.picadata`。
  originalProject,

  /// venera 导出的 `.venera`。
  venera,
}

/// venera 的导入方式（第 5 步）。
enum VeneraImportMode {
  /// 只导入包内数据，不碰磁盘上已下载的漫画。
  dataOnly,

  /// 包内数据 + 把 venera 下载根登记成暂存库，并设置本应用下载目录。
  withDownloadDir,
}

/// 引导里的三选：venera 的已下载作品要不要在导入后搬到本应用下载目录
/// （89 §15.2 C / §15.9）。
enum VeneraImportMoveChoice {
  /// 导入完成后自动搬（进入进度页，可取消 / 离页继续 / 重启续跑）。
  move,

  /// 不搬：作品留在 venera 原下载目录里，不移动任何文件。
  keep,

  /// 以后再说（= 不搬）：之后可在「已匹配」页点「全部搬到本应用下载目录」。
  later,
}

/// 引导三选结果的 prefs 键（存 `move` / `keep` / `later`；`venera_` 前缀）。
const String kVeneraImportMoveChoicePrefsKey = 'venera_import_move_choice';

/// 记下引导三选结果（尽力而为：写不进 prefs 不影响导入流程）。
Future<void> saveVeneraImportMoveChoice(VeneraImportMoveChoice choice) async {
  final preferences = await SharedPreferences.getInstance();
  await preferences.setString(kVeneraImportMoveChoicePrefsKey, choice.name);
}

/// 读上次的引导三选结果；未选 / 值未知 → null。
Future<VeneraImportMoveChoice?> loadVeneraImportMoveChoice() async {
  try {
    final preferences = await SharedPreferences.getInstance();
    final raw = preferences.getString(kVeneraImportMoveChoicePrefsKey);
    for (final value in VeneraImportMoveChoice.values) {
      if (value.name == raw) return value;
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// 引导内部的步骤枚举（可见路径由 `_visibleSteps` 动态生成，不按固定下标）。
///
/// 89 §14.14 在 venera 分支插入了 `veneraHasDownloads` / `veneraDownloadListGuide`
/// 两步：原项目分支仍沿用 70 号计划的步骤顺序。
enum _ImportGuideStep {
  welcome,
  packageKind,
  packageFile,
  hasOldDownloads,
  setupDownloadDir,
  veneraHasDownloads,
  veneraDownloadListGuide,
  veneraMode,
  veneraSource,
  veneraTarget,
  veneraMoveChoice,
  running,
  result,
}

/// 选数据包文件（测试注入用；为空走平台选择器）。
typedef ImportPackageFilePicker = Future<String?> Function(
  BuildContext context,
  ImportPackageKind kind,
);

/// 选目录（测试注入用；为空走平台选择器）。
typedef ImportDirectoryPicker = Future<String?> Function(
  BuildContext context, {
  required String title,
  String? initialPath,
});

/// `.picadata` 导入（测试注入用；为空调 [UserDataTransfer.import]）。
typedef OriginalProjectImporter = Future<UserDataTransferResult> Function(
  String packagePath,
);

/// `.venera` 包内数据导入（测试注入用；为空调 [UserDataTransfer.importVenera]）。
///
/// 两个 bool 是 89 §3 / §3.1 的引导选择（是否在 venera 里存过漫画 / 模式是否
/// 处理下载文件），原样透传给 [UserDataTransfer.importVenera] 决定「已下载清单」
/// 是否按名认领。为 `required` 命名参数，防止新调用点忘了传而静默退回 skipped。
typedef VeneraPackageImporter = Future<UserDataTransferResult> Function(
  String packagePath, {
  required bool guideSaidHasDownloadList,
  required bool modeProcessesDownloads,
});

/// `.venera` 解码（测试注入用；为空调 [decodeVeneraPackage]）。
typedef VeneraPackageDecoder = Future<VeneraPackage> Function(Uint8List bytes);

/// 读取数据包字节（测试注入用；为空调 `File(path).readAsBytes()`）。
///
/// 之所以也设注入点：widget 测试的 fake async 推不动真实文件 IO，但没有
/// 字节就无法走到 venera 的「解码 → 覆盖判定 → 暂存库」链路。
typedef ImportPackageBytesReader = Future<Uint8List> Function(String path);

/// venera 暂存库构建（测试注入用；为空调 [VeneraImportStaging.build]）。
typedef VeneraStagingBuilder = Future<VeneraStagingResult> Function({
  required String rootPath,
  required Map<String, VeneraCoveredItem> coverageIndex,
  void Function(int done, int total)? onProgress,
});

/// 应用本应用下载目录（测试注入用；为空调 [applyDownloadRootFromGuide]）。
typedef DownloadRootApplier = Future<bool> Function(
  BuildContext context,
  String path,
);

/// 暂存库建成后把覆盖基线同步进匹配队列（89 §14.3.5-1；测试注入用）。
///
/// 为空时调 [VeneraMatchSyncer.syncFromStaging]；同步失败由调用方记 warning，
/// 不阻断导入（沿用本页「每步独立降级」的风格）。
typedef VeneraMatchSyncAfterStaging = Future<void> Function({
  required String rootPath,
  required Map<String, VeneraCoveredItem> coverageIndex,
});

/// 通用导入指引页（普通路由，可反复进入）。
class ImportGuidePage extends StatefulWidget {
  const ImportGuidePage({
    super.key,
    this.pickPackageFile,
    this.pickDirectory,
    this.importOriginalProject,
    this.importVeneraPackage,
    this.readPackageBytes,
    this.decodeVenera,
    this.buildVeneraStaging,
    this.applyDownloadRoot,
    this.syncMatchAfterStaging,
    this.matchManagementPageBuilder,
    this.moveController,
    this.moveProgressPageBuilder,
    this.networkReachabilityProbe,
    this.postImportPageBuilder,
    this.postImportUpdateRunner,
    this.postImportMatchRunner,
    this.postImportStore,
    this.postImportPrecheckProbe,
    this.postImportFolderPicker,
  });

  /// 选数据包文件；为空时按平台走内置浏览器 / 系统选择器。
  final ImportPackageFilePicker? pickPackageFile;

  /// 选目录；为空时按平台走内置浏览器 / 系统选择器。
  final ImportDirectoryPicker? pickDirectory;

  /// `.picadata` 导入；为空时调 [UserDataTransfer.import]。
  final OriginalProjectImporter? importOriginalProject;

  /// `.venera` 包内数据导入；为空时调 [UserDataTransfer.importVenera]。
  final VeneraPackageImporter? importVeneraPackage;

  /// 读取数据包字节；为空时调 `File(path).readAsBytes()`。
  final ImportPackageBytesReader? readPackageBytes;

  /// `.venera` 解码；为空时调 [decodeVeneraPackage]。
  final VeneraPackageDecoder? decodeVenera;

  /// venera 暂存库构建；为空时调 [VeneraImportStaging.build]。
  final VeneraStagingBuilder? buildVeneraStaging;

  /// 应用本应用下载目录；为空时调 [applyDownloadRootFromGuide]。
  final DownloadRootApplier? applyDownloadRoot;

  /// 暂存库成功后的匹配队列基线同步；为空时调 [VeneraMatchSyncer.syncFromStaging]。
  final VeneraMatchSyncAfterStaging? syncMatchAfterStaging;

  /// 「看看匹配进度」跳转的页面构造（测试注入用；为空打开 [VeneraImportManagementPage]）。
  final WidgetBuilder? matchManagementPageBuilder;

  /// 搬迁控制器（引导里选「搬」后导入完成时启动）；为空用
  /// [VeneraMoveController.instance]。
  final VeneraMoveController? moveController;

  /// 搬迁进度页构造（测试注入用；为空打开 [VeneraMoveProgressPage]）。
  final WidgetBuilder? moveProgressPageBuilder;

  /// 网络可用性探针（测试注入；为空用 [defaultNetworkReachabilityProbe]）。
  ///
  /// 导入 venera 包内数据之前的网络闸门（124 §124.14）用：返回 false =
  /// 网络不可用 → 暂停等用户开代理后点「继续」重探。widget 测试必须注入假
  /// 探针（FakeAsync 里真实 HTTP 会挂死 / 出外网）。
  final Future<bool> Function()? networkReachabilityProbe;

  /// 导入后「更新信息 + 匹配」进度页构造（测试注入用；为空打开
  /// [VeneraPostImportPage]）。只在 venera · 连同下载目录 · 暂存库建成且
  /// 导入成功时用（124 §124.16）。
  final WidgetBuilder? postImportPageBuilder;

  /// 进度页「更新信息」阶段注入；为空用真实 [updateLocalFavoritesCardInfo]。
  final VeneraPostImportUpdateRunner? postImportUpdateRunner;

  /// 进度页匹配执行器注入；为空新建真实 [VeneraMatchRunner]。
  final VeneraMatchRunner? postImportMatchRunner;

  /// 进度页匹配库注入；为空用 [VeneraMatchStore.instance]。
  final VeneraMatchStore? postImportStore;

  /// 进度页匹配前静态预检探针注入；为空用默认（不联网）。
  final VeneraMatchPrecheckProbe? postImportPrecheckProbe;

  /// 进度页手选收藏夹弹层注入；为空用现成的 [showVeneraDownloadListFolderPicker]。
  final VeneraPostImportFolderPicker? postImportFolderPicker;

  @override
  State<ImportGuidePage> createState() => _ImportGuidePageState();
}

class _ImportGuidePageState extends State<ImportGuidePage> {
  // ── 选择阶段 ─────────────────────────────────────────────────────────────

  ImportPackageKind? _kind;
  VeneraImportMode? _mode;
  String? _packagePath;

  /// venera 下载根（第 6 步；暂存区，文件不移动）。
  String? _sourceDir;

  /// 本应用下载目录（第 7 步；最终归宿）。
  String? _targetDir;

  /// 第 3 步的回答：null = 还没选。
  bool? _hasOldDownloads;

  /// venera 步骤 3 的回答：有没有在 venera 里存过漫画（= 有无「已下载清单」）。
  /// null = 还没选。
  bool? _guideSaidHasDownloadList;

  /// 引导三选（搬 / 不搬 / 以后再说）：只对 venera · 连同下载目录出现。null = 还没选。
  VeneraImportMoveChoice? _moveChoice;

  /// 解码出的 `.venera` 包（只留在本页 State；结果页手动选夹用它的收藏夹列表）。
  VeneraPackage? _decodedPackage;

  /// 结果页手动选择的「已下载清单」收藏夹（仅本次结果页；同时写 prefs 供匹配页读）。
  VeneraManualDownloadListSelection? _manualDownloadListSelection;

  // ── 执行 / 结果 ──────────────────────────────────────────────────────────

  bool _running = false;
  bool _completed = false;
  int _done = 0;
  int _total = 0;
  String _stage = '';
  UserDataTransferResult? _result;

  /// venera 分支的覆盖统计（只在暂存库构建成功时有意义）。
  int _covered = 0;
  int _uncovered = 0;
  bool _stagingBuilt = false;

  /// 执行期自己捕获的降级信息（单步失败不中断，汇总到结果页）。
  List<String> _runWarnings = const <String>[];

  /// 网络闸门里用户点了「取消」：中止导入、回到选择阶段的最后一步（不是
  /// 结果页——导入还没开始，不该显示「导入失败」）。`_running` 结束后
  /// [GuidePageScaffold] 会被重建，用 [GuidePageScaffold.initialStep] 回到
  /// 最后一步（「开始导入」），已选内容全部保留在 State 里。
  bool _returnToFinishStep = false;

  /// 底栏上方的错误提示。
  ///
  /// 为什么需要它：骨架的 `canAdvance` 只控制「继续」，最后一步的「开始导入」
  /// 按钮**始终可点**（与「下载目录选择引导」的「完成」一致）。所以最后的
  /// 前置条件（选模式 / 选目标目录 / 回答已下载问题）必须在 [_beginRun] 里再
  /// 校验一次，不满足就用这个提示拦在原地，而不是带着空必填项进入执行。
  String? _errorText;

  /// 完整可见步骤路径（动态生成，绝不按固定下标判断）。
  ///
  /// 尚未做出选择时按「最常见的默认」兜底，这样步骤总数不会缩成只剩欢迎页
  /// （骨架的最后一步会显示「开始导入」，只有一步时没法继续）：
  ///
  /// - 原项目 · 无已下载：0 → 1 → 2 → 3 → 8 → 9
  /// - 原项目 · 有已下载：0 → 1 → 2 → 3 → 4 → 8 → 9
  /// - venera · 跳过清单 · 仅数据：0 → 1 → 2 → 3 → 5 → 8 → 9
  /// - venera · 建清单 · 仅数据：0 → 1 → 2 → 3 → 4 → 5 → 8 → 9
  /// - venera · 跳过清单 · 连同目录：0 → 1 → 2 → 3 → 5 → 6 → 7 → 8 → 9
  /// - venera · 建清单 · 连同目录：0 → 1 → 2 → 3 → 4 → 5 → 6 → 7 → 8 → 9
  List<_ImportGuideStep> get _visibleSteps {
    if ((_kind ?? ImportPackageKind.originalProject) ==
        ImportPackageKind.originalProject) {
      return <_ImportGuideStep>[
        _ImportGuideStep.welcome,
        _ImportGuideStep.packageKind,
        _ImportGuideStep.packageFile,
        _ImportGuideStep.hasOldDownloads,
        if (_hasOldDownloads ?? false) _ImportGuideStep.setupDownloadDir,
        _ImportGuideStep.running,
        _ImportGuideStep.result,
      ];
    }
    return <_ImportGuideStep>[
      _ImportGuideStep.welcome,
      _ImportGuideStep.packageKind,
      _ImportGuideStep.packageFile,
      _ImportGuideStep.veneraHasDownloads,
      if (_guideSaidHasDownloadList ?? false)
        _ImportGuideStep.veneraDownloadListGuide,
      _ImportGuideStep.veneraMode,
      if ((_mode ?? VeneraImportMode.dataOnly) ==
          VeneraImportMode.withDownloadDir) ...<_ImportGuideStep>[
        _ImportGuideStep.veneraSource,
        _ImportGuideStep.veneraTarget,
        _ImportGuideStep.veneraMoveChoice,
      ],
      _ImportGuideStep.running,
      _ImportGuideStep.result,
    ];
  }

  /// 交给 [GuidePageScaffold] 的步骤：去掉「执行中」「结果」（它们各自整页渲染）。
  List<_ImportGuideStep> get _selectionSteps => _visibleSteps
      .where(
        (step) =>
            step != _ImportGuideStep.running &&
            step != _ImportGuideStep.result,
      )
      .toList(growable: false);

  /// 当前生效的本应用下载目录（空串 = 应用默认位置）。
  String get _currentDownloadDir {
    final value = appdata.settings[downloadDirectorySettingIndex].trim();
    return value.isEmpty ? '默认位置（应用私有目录）' : value;
  }

  /// 目标目录是否与 venera 下载根撞在同一位置（归一化后比较）。
  bool get _targetDirConflictsWithSource {
    final source = _normalizeDir(_sourceDir ?? '');
    final target = _normalizeDir(_targetDir ?? '');
    return source.isNotEmpty && target.isNotEmpty && source == target;
  }

  bool get _canUseTargetDir =>
      _normalizeDir(_targetDir ?? '').isNotEmpty && !_targetDirConflictsWithSource;

  /// 每一步能否继续（index 是 [_selectionSteps] 的可见下标）。
  bool _canAdvance(int index) {
    final steps = _selectionSteps;
    if (index < 0 || index >= steps.length) return false;
    return switch (steps[index]) {
      _ImportGuideStep.welcome => true,
      _ImportGuideStep.packageKind => _kind != null,
      _ImportGuideStep.packageFile =>
        (_packagePath ?? '').trim().isNotEmpty,
      _ImportGuideStep.hasOldDownloads => _hasOldDownloads != null,
      _ImportGuideStep.setupDownloadDir => true,
      _ImportGuideStep.veneraHasDownloads => _guideSaidHasDownloadList != null,
      _ImportGuideStep.veneraDownloadListGuide => true,
      _ImportGuideStep.veneraMode => _mode != null,
      _ImportGuideStep.veneraSource => (_sourceDir ?? '').trim().isNotEmpty,
      _ImportGuideStep.veneraTarget => _canUseTargetDir,
      _ImportGuideStep.veneraMoveChoice => _moveChoice != null,
      _ImportGuideStep.running || _ImportGuideStep.result => false,
    };
  }

  /// 「开始导入」的前置条件；null = 可以开始。
  ///
  /// 骨架最后一步的按钮不受 [GuidePageScaffold.canAdvance] 控制（见
  /// [_errorText] 的说明），所以这里必须把所有必填项再核一遍。
  String? _blockingReason() {
    final kind = _kind;
    if (kind == null) {
      return '请先选择要导入的数据类型';
    }
    if ((_packagePath ?? '').trim().isEmpty) {
      return '请先选择要导入的数据包';
    }
    if (kind == ImportPackageKind.originalProject) {
      if (_hasOldDownloads == null) {
        return '请先回答「有没有以前需要导入的已下载漫画」';
      }
      return null;
    }
    if (_guideSaidHasDownloadList == null) {
      return '请先回答「有没有在 venera 里存过漫画」';
    }
    final mode = _mode;
    if (mode == null) {
      return '请先选择导入模式';
    }
    if (mode == VeneraImportMode.withDownloadDir) {
      if ((_sourceDir ?? '').trim().isEmpty) {
        return '请先选择 venera 的下载根';
      }
      if ((_targetDir ?? '').trim().isEmpty) {
        return '请先选择本应用下载目录';
      }
      if (_targetDirConflictsWithSource) {
        return '不能和 venera 下载目录选同一个位置';
      }
      if (_moveChoice == null) {
        return '请先选择要不要把已下载的作品搬到本应用下载目录';
      }
    }
    return null;
  }

  /// 用户做出新的选择后清掉上一次的拦截提示。
  void _clearError() {
    if (_errorText != null) {
      _errorText = null;
    }
  }

  String _stepLabel(_ImportGuideStep step) => switch (step) {
        _ImportGuideStep.welcome => '欢迎',
        _ImportGuideStep.packageKind => '选择导入类型',
        _ImportGuideStep.packageFile => '选择数据包',
        _ImportGuideStep.hasOldDownloads => '是否有已下载漫画',
        _ImportGuideStep.setupDownloadDir => '设置下载目录',
        _ImportGuideStep.veneraHasDownloads => 'venera 是否存过漫画',
        _ImportGuideStep.veneraDownloadListGuide => '建已下载清单收藏夹',
        _ImportGuideStep.veneraMode => '选择导入模式',
        _ImportGuideStep.veneraSource => '选择 venera 下载目录',
        _ImportGuideStep.veneraTarget => '选择本应用下载目录',
        _ImportGuideStep.veneraMoveChoice => '是否搬到本应用下载目录',
        _ImportGuideStep.running => '执行中',
        _ImportGuideStep.result => '结果',
      };

  /// 把路径归一化后比较：统一分隔符、去掉末尾多余斜杠。
  String _normalizeDir(String path) {
    var normalized = path.trim().replaceAll('\\', '/');
    while (normalized.length > 1 && normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  /// 取路径最后一段（展示已选文件名用）。
  String _fileName(String path) {
    final normalized = path.trim().replaceAll('\\', '/');
    final index = normalized.lastIndexOf('/');
    return index < 0 ? normalized : normalized.substring(index + 1);
  }

  @override
  Widget build(BuildContext context) {
    if (_running) {
      return _buildRunningPage(context);
    }
    if (_completed) {
      return _buildResultPage(context);
    }
    final steps = _selectionSteps;
    return GuidePageScaffold(
      // 网络闸门点「取消」后回到最后一步（「开始导入」）：已选内容都在，
      // 不用从欢迎页重新翻；再点「开始导入」会重新过闸门。
      initialStep: _returnToFinishStep && steps.isNotEmpty
          ? steps.length - 1
          : 0,
      stepCount: steps.length,
      stepLabels: <String>[for (final step in steps) _stepLabel(step)],
      buildStep: _buildSelectionStep,
      canAdvance: _canAdvance,
      onFinish: _beginRun,
      finishLabel: '开始导入',
      errorText: _errorText,
      // 首步返回 = 直接退出（本页是普通路由，可随时重进）。
      onBackPressed: () => Navigator.of(context).pop(),
    );
  }

  // ── 占位实现（后续批次填充） ──────────────────────────────────────────────

  Widget _buildSelectionStep(BuildContext context, int index) {
    final steps = _selectionSteps;
    if (index < 0 || index >= steps.length) {
      // 动态步骤数刚变短时骨架可能先重建一帧再钳位；这一帧给空内容而不是
      // 越界取下标（骨架自己的 didUpdateWidget 会立刻把当前步钳到合法范围）。
      return const SizedBox.shrink();
    }
    return switch (steps[index]) {
      _ImportGuideStep.welcome => _buildWelcomeStep(context),
      _ImportGuideStep.packageKind => _buildKindStep(context),
      _ImportGuideStep.packageFile => _buildPackageStep(context),
      _ImportGuideStep.hasOldDownloads => _buildHasDownloadsStep(context),
      _ImportGuideStep.setupDownloadDir =>
        _buildSetupDownloadDirStep(context),
      _ImportGuideStep.veneraHasDownloads =>
        _buildVeneraHasDownloadsStep(context),
      _ImportGuideStep.veneraDownloadListGuide =>
        _buildVeneraDownloadListGuideStep(context),
      _ImportGuideStep.veneraMode => _buildModeStep(context),
      _ImportGuideStep.veneraSource => _buildSourceStep(context),
      _ImportGuideStep.veneraTarget => _buildTargetStep(context),
      _ImportGuideStep.veneraMoveChoice => _buildMoveChoiceStep(context),
      // 「执行中」「结果」已从 _selectionSteps 里排除，走不到这里。
      _ImportGuideStep.running || _ImportGuideStep.result =>
        const SizedBox.shrink(),
    };
  }

  // ── 选择阶段的交互 ──────────────────────────────────────────────────────

  void _selectKind(ImportPackageKind kind) {
    if (_kind == kind) return;
    setState(() {
      _clearError();
      _kind = kind;
      // 扩展名随类型变，已选包必须重选；另一分支专属的选择也一起清掉，
      // 避免用户看到「上次选的 venera 目录」误以为已对当前类型生效。
      _packagePath = null;
      _decodedPackage = null;
      _manualDownloadListSelection = null;
      if (kind == ImportPackageKind.originalProject) {
        _mode = null;
        _sourceDir = null;
        _targetDir = null;
        _guideSaidHasDownloadList = null;
        _moveChoice = null;
      } else {
        _hasOldDownloads = null;
        _moveChoice = null;
      }
    });
  }

  void _selectMode(VeneraImportMode mode) {
    if (_mode == mode) return;
    setState(() {
      _clearError();
      _mode = mode;
    });
  }

  void _selectHasOldDownloads(bool value) {
    if (_hasOldDownloads == value) return;
    setState(() {
      _clearError();
      _hasOldDownloads = value;
    });
  }

  /// venera 步骤 3 的回答（是否在 venera 里存过漫画 = 有没有已下载清单要认领）。
  void _selectGuideHasDownloadList(bool value) {
    if (_guideSaidHasDownloadList == value) return;
    setState(() {
      _clearError();
      _guideSaidHasDownloadList = value;
    });
  }

  Future<void> _choosePackage() async {
    final picked = await _pickPackageFile();
    if (!mounted || picked == null) return;
    setState(() {
      _clearError();
      _packagePath = picked;
    });
  }

  Future<void> _chooseSourceDir() async {
    final picked = await _pickDirectory(
      title: '选择 venera 的下载根'.tl,
      initialPath: _sourceDir,
    );
    if (!mounted || picked == null) return;
    setState(() {
      _clearError();
      _sourceDir = picked;
    });
  }

  Future<void> _chooseTargetDir() async {
    // 起点用当前生效值，用户通常只是在它附近改一层。
    final current = appdata.settings[downloadDirectorySettingIndex].trim();
    final picked = await _pickDirectory(
      title: '选择本应用下载目录'.tl,
      initialPath: current.isEmpty ? _targetDir : current,
    );
    if (!mounted || picked == null) return;
    setState(() {
      _clearError();
      _targetDir = picked;
    });
  }

  /// 打开 71 号的下载目录选择引导（复用同一页，不复制它的文案）。
  Future<void> _openDownloadDirectoryGuide(int initialStep) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => DownloadDirectoryGuidePage(initialStep: initialStep),
      ),
    );
  }

  /// 选数据包：Android 走内置文件浏览器（按类型过滤扩展名），其它平台回退
  /// 系统文件选择器 —— 与既有「导入用户数据」对话框完全同一套平台策略。
  Future<String?> _pickPackageFile() async {
    final kind = _kind ?? ImportPackageKind.originalProject;
    final custom = widget.pickPackageFile;
    if (custom != null) {
      return custom(context, kind);
    }
    final extensions = <String>[
      kind == ImportPackageKind.originalProject ? 'picadata' : 'venera',
    ];
    switch (resolveUserDataImportMode()) {
      case UserDataImportMode.internalFileBrowser:
        return openInternalDirectoryBrowser(
          context,
          title: '选择要导入的数据包'.tl,
          purpose: DirectoryBrowserPurpose.pickFile,
          fileExtensions: extensions,
        );
      case UserDataImportMode.systemFilePicker:
        try {
          final picked = await FilePicker.platform.pickFiles();
          final files = picked?.files ?? const <PlatformFile>[];
          return files.isEmpty ? null : files.first.path;
        } catch (error) {
          if (mounted) {
            _showHint('打开文件选择器失败：$error');
          }
          return null;
        }
    }
  }

  /// 选目录：与 71 号「浏览」按钮同一条 `browseDownloadDirectory`
  /// （Android 内置浏览器 / 桌面平台选择器）。
  Future<String?> _pickDirectory({
    required String title,
    String? initialPath,
  }) async {
    final custom = widget.pickDirectory;
    if (custom != null) {
      return custom(context, title: title, initialPath: initialPath);
    }
    return browseDownloadDirectory(
      context,
      title: title,
      purpose: DirectoryBrowserPurpose.downloadDestination,
      initialPath: initialPath,
      fallbackPicker: _pickDirectoryFromSystem,
    );
  }

  Future<String?> _pickDirectoryFromSystem() async {
    try {
      return await FilePicker.platform.getDirectoryPath();
    } catch (_) {
      return null;
    }
  }

  void _showHint(String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  // ── 选择阶段的步骤内容 ──────────────────────────────────────────────────

  Widget _buildWelcomeStep(BuildContext context) {
    final theme = Theme.of(context);
    return _stepColumn(context, <Widget>[
      Center(
        child: Icon(
          Icons.move_to_inbox_outlined,
          size: 56,
          color: theme.colorScheme.primary,
        ),
      ),
      const SizedBox(height: 16),
      _stepTitle(context, '把你在别处积累的数据搬进来'),
      _paragraph(
        context,
        '这个引导会带你走完一次导入：先选数据包，再决定要不要把已经下载的漫画'
            '也接过来，最后确认写入。选中文件之前不会改动任何数据。',
      ),
      _panel(
        context,
        icon: Icons.folder_copy_outlined,
        title: '两条来源',
        children: <Widget>[
          _bullet(
            context,
            '原项目 PicaComic / 本应用导出的 .picadata：设置、账号、历史、本地收藏',
          ),
          _bullet(context, 'venera 导出的 .venera：收藏、历史、图片收藏、Cookie、账号'),
          _bullet(context, 'venera 还能把已下载的漫画按原位置接进本应用的已下载页'),
        ],
      ),
      _paragraph(
        context,
        '导入是合并写库，不会删除本应用已有的记录；原数据包也不会被改动。'
            '账号与登录凭据通常要在重启应用后才完整生效。',
      ),
      _paragraph(context, '准备好之后点「继续」。'),
    ]);
  }

  Widget _buildKindStep(BuildContext context) {
    return _stepColumn(context, <Widget>[
      _stepTitle(context, '你要导入哪种数据？'),
      _paragraph(context, '两种包的来源和能带过来的内容不同，先选一个。'),
      _optionCard(
        context,
        key: const ValueKey('import-guide-kind-original'),
        icon: Icons.archive_outlined,
        title: '原项目数据（.picadata）',
        subtitle: '设置、账号与登录凭据、历史记录、本地收藏。'
            '兼容原项目 PicaComic 的导出包，也兼容本应用自己的备份。',
        selected: _kind == ImportPackageKind.originalProject,
        onTap: () => _selectKind(ImportPackageKind.originalProject),
      ),
      const SizedBox(height: 8),
      _optionCard(
        context,
        key: const ValueKey('import-guide-kind-venera'),
        icon: Icons.swap_horiz,
        title: 'venera 数据（.venera）',
        subtitle: '收藏、历史、图片收藏、Cookie、账号；'
            '还可以把 venera 已下载的漫画按原位置登记过来。',
        selected: _kind == ImportPackageKind.venera,
        onTap: () => _selectKind(ImportPackageKind.venera),
      ),
      const SizedBox(height: 12),
      _paragraph(context, '选好后点「继续」。'),
    ]);
  }

  Widget _buildPackageStep(BuildContext context) {
    final theme = Theme.of(context);
    final isOriginal = (_kind ?? ImportPackageKind.originalProject) ==
        ImportPackageKind.originalProject;
    final picked = _packagePath?.trim() ?? '';
    return _stepColumn(context, <Widget>[
      _stepTitle(context, '选择数据包'),
      _paragraph(
        context,
        isOriginal
            ? '选原项目导出的 .picadata 文件（本应用自己备份的也可以）。'
            : '选 venera 导出的 .venera 文件。',
      ),
      _panel(
        context,
        icon: Icons.upload_file_outlined,
        title: '怎么拿到这个文件',
        children: <Widget>[
          _paragraph(
            context,
            isOriginal
                ? '在原项目（或本应用）里打开「设置 → 数据管理 → 导出用户数据」，'
                    '把导出的 .picadata 文件放到手机里好找的位置。'
                : '在 venera 里打开「设置 → 导出数据」，'
                    '把导出的 .venera 文件放到手机里好找的位置。',
          ),
        ],
      ),
      if (picked.isNotEmpty) ...<Widget>[
        _paragraph(context, '已选择：', secondary: false),
        Text(
          _fileName(picked),
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        _pathExample(context, picked),
        const SizedBox(height: 12),
      ],
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          key: const ValueKey('import-guide-pick-package'),
          onPressed: _choosePackage,
          icon: const Icon(Icons.folder_open, size: 18),
          label: Text(picked.isEmpty ? '选择文件'.tl : '重新选择'.tl),
        ),
      ),
      const SizedBox(height: 12),
      _paragraph(
        context,
        isOriginal
            ? '只支持 .picadata 文件；选的是文件本身，不是它所在的文件夹。'
            : '只支持 .venera 文件；选的是文件本身，不是它所在的文件夹。',
      ),
    ]);
  }

  Widget _buildHasDownloadsStep(BuildContext context) {
    return _stepColumn(context, <Widget>[
      _stepTitle(context, '你有原来 app 或本 app 以前需要导入的已下载漫画吗？'),
      _paragraph(
        context,
        '这个问题只决定下一步要不要先设置下载目录。数据包里不含已下载的图片，'
            '所以「有」也只是带你把目录设好，不会扫描或移动任何文件。',
      ),
      _optionCard(
        context,
        key: const ValueKey('import-guide-has-downloads-yes'),
        icon: Icons.download_done_outlined,
        title: '有',
        subtitle: '下一步先带你把本应用的下载目录设好，'
            '导入完成后就能在「已下载」里看到。',
        selected: _hasOldDownloads == true,
        onTap: () => _selectHasOldDownloads(true),
      ),
      const SizedBox(height: 8),
      _optionCard(
        context,
        key: const ValueKey('import-guide-has-downloads-no'),
        icon: Icons.skip_next_outlined,
        title: '没有',
        subtitle: '只导入列表、历史与收藏，不处理已下载文件。',
        selected: _hasOldDownloads == false,
        onTap: () => _selectHasOldDownloads(false),
      ),
    ]);
  }

  Widget _buildSetupDownloadDirStep(BuildContext context) {
    return _stepColumn(context, <Widget>[
      _stepTitle(context, '去设置本应用下载目录'),
      _paragraph(context, '先把目录设好，导入完成后就能在「已下载」里看到你的漫画。'),
      _panel(
        context,
        icon: Icons.sd_storage_outlined,
        title: '如果你的旧 app 把漫画存在应用内部目录',
        children: <Widget>[
          _paragraph(
            context,
            '应用内部目录（/Android/data/<包名>/...）在卸载 app 后会一起消失，'
                '别的应用和电脑也读不到。',
          ),
          _paragraph(
            context,
            '点下面的按钮进入下载目录引导：它会先问「你的漫画现在在哪」；'
                '如果还在旧 app 的私有目录，它会教你在旧 app 里改下载目录，'
                '让它自己迁移到公共目录。',
          ),
        ],
      ),
      Align(
        alignment: Alignment.centerLeft,
        child: FilledButton.tonalIcon(
          key: const ValueKey('import-guide-open-download-guide'),
          onPressed: () => _openDownloadDirectoryGuide(1),
          icon: const Icon(Icons.arrow_forward, size: 18),
          label: Text('去设置本应用下载目录'.tl),
        ),
      ),
      const SizedBox(height: 12),
      _paragraph(
        context,
        '看完返回本页即可继续；也可以先跳过，导入完成后再去设置里补。',
      ),
    ]);
  }

  /// 步骤 3：你有没有在 venera 里存过漫画？（89 §3）
  ///
  /// 选「我有下载，继续」→ 步骤 4 教用户建「已下载清单」收藏夹，并在导入时
  /// 按名字认领；选「没有，跳过」→ 不检查，静默跳过。
  Widget _buildVeneraHasDownloadsStep(BuildContext context) {
    return _stepColumn(context, <Widget>[
      _stepTitle(context, '你有没有在 venera 里存过漫画？'),
      _paragraph(
        context,
        '这一步只影响「已下载清单」：venera 里已经下载过的作品，需要在它自己的'
            '收藏夹里留一份名单，本应用导入时才能按名字认出来、给它们补上来源。',
      ),
      _optionCard(
        context,
        key: const ValueKey('import-guide-venera-has-downloads-yes'),
        icon: Icons.download_done_outlined,
        title: '我有下载，继续',
        subtitle: '下一步先带你在 venera 里建一个「PicaKeep-已下载」收藏夹，'
            '把已下载的作品放进去。',
        selected: _guideSaidHasDownloadList == true,
        onTap: () => _selectGuideHasDownloadList(true),
      ),
      const SizedBox(height: 8),
      _optionCard(
        context,
        key: const ValueKey('import-guide-venera-has-downloads-no'),
        icon: Icons.skip_next_outlined,
        title: '没有，跳过',
        subtitle: '不检查已下载清单，直接选择导入模式。',
        selected: _guideSaidHasDownloadList == false,
        onTap: () => _selectGuideHasDownloadList(false),
      ),
      const SizedBox(height: 12),
      _paragraph(
        context,
        '选错也没关系：导入完成后如果没找到清单，还可以手动挑一个收藏夹当'
            '「已下载清单」。',
      ),
    ]);
  }

  /// 步骤 4：在 venera 里建「已下载清单」收藏夹（名字可复制）。
  Widget _buildVeneraDownloadListGuideStep(BuildContext context) {
    final theme = Theme.of(context);
    return _stepColumn(context, <Widget>[
      _stepTitle(context, '在 venera 里建一个「已下载清单」收藏夹'),
      _paragraph(
        context,
        '照着下面 5 步做，把已经下载的漫画放进一个固定名字的收藏夹：',
      ),
      _panel(
        context,
        icon: Icons.playlist_add_check_circle_outlined,
        title: '建收藏夹步骤',
        children: <Widget>[
          _bullet(context, '① 打开 venera'),
          _bullet(context, '② 收藏 → + 新建'),
          _bullet(context, '③ 名字粘贴「$veneraDownloadListFolderName」'),
          _bullet(context, '④ 已下载页 → 全选'),
          _bullet(context, '⑤ 加入那个收藏夹'),
        ],
      ),
      Container(
        key: const ValueKey('import-guide-download-list-name-panel'),
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                veneraDownloadListFolderName,
                key: const ValueKey('import-guide-download-list-name'),
                style: theme.textTheme.titleMedium?.copyWith(
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonalIcon(
              key: const ValueKey('import-guide-copy-download-list-name'),
              onPressed: _copyDownloadListName,
              icon: const Icon(Icons.copy, size: 16),
              label: Text('复制'.tl),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      _paragraph(
        context,
        '名字要一字不差（大小写、横杠都会被核对）；建好并放好作品后回到这里点'
            '「继续」。',
      ),
    ]);
  }

  /// 复制「已下载清单」收藏夹名（步骤 4）。
  Future<void> _copyDownloadListName() async {
    try {
      await Clipboard.setData(
        const ClipboardData(text: veneraDownloadListFolderName),
      );
      _showHint('已复制：$veneraDownloadListFolderName');
    } catch (error) {
      _showHint('复制失败：$error');
    }
  }

  Widget _buildModeStep(BuildContext context) {
    return _stepColumn(context, <Widget>[
      _stepTitle(context, '要连同 venera 的下载目录一起接过来吗？'),
      _paragraph(
        context,
        '包内数据和磁盘上已经下载的漫画是分开的：前者一定能导入，后者需要本应用'
            '知道 venera 把作品放在哪。',
      ),
      _optionCard(
        context,
        key: const ValueKey('import-guide-mode-data-only'),
        icon: Icons.dataset_outlined,
        title: '仅导入数据',
        subtitle: '收藏、历史、图片收藏、Cookie、账号。'
            '立即完成，不碰磁盘上的漫画文件。',
        selected: _mode == VeneraImportMode.dataOnly,
        onTap: () => _selectMode(VeneraImportMode.dataOnly),
      ),
      const SizedBox(height: 8),
      _optionCard(
        context,
        key: const ValueKey('import-guide-mode-with-dir'),
        icon: Icons.drive_file_move_outline,
        title: '连同下载目录',
        subtitle: '在 venera 的下载根生成暂存库，再把本应用的下载目录指向最终归宿。',
        selected: _mode == VeneraImportMode.withDownloadDir,
        onTap: () => _selectMode(VeneraImportMode.withDownloadDir),
      ),
      const SizedBox(height: 12),
      _paragraph(
        context,
        '「连同下载目录」不会移动、改名或删除任何漫画文件：它只在 venera 原目录'
            '写一个 download.db，文件仍留在原处。',
      ),
    ]);
  }

  Widget _buildSourceStep(BuildContext context) {
    final source = _sourceDir?.trim() ?? '';
    return _stepColumn(context, <Widget>[
      _stepTitle(context, 'venera 的下载根在哪里？'),
      _paragraph(
        context,
        '选 venera 设置里显示的下载目录（作品文件夹直接摆在它下面）。'
            '这里只作暂存区：导入会在里面写一个 download.db，'
            '文件本身不会移动、不会改名。',
      ),
      if (source.isEmpty)
        _paragraph(context, '还没有选择目录。', secondary: false)
      else
        _pathExample(context, source),
      const SizedBox(height: 12),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          key: const ValueKey('import-guide-browse-source'),
          onPressed: _chooseSourceDir,
          icon: const Icon(Icons.folder_open, size: 18),
          label: Text(source.isEmpty ? '浏览选择'.tl : '重新选择'.tl),
        ),
      ),
      const SizedBox(height: 12),
      _panel(
        context,
        icon: Icons.info_outline,
        title: '选之前确认',
        children: <Widget>[
          _bullet(context, '这个目录里应该直接能看到一个个作品文件夹'),
          _bullet(context, '本应用会在里面新增 download.db（以及 SQLite 日志文件）'),
          _bullet(context, '选错只会让暂存库建不起来，不会丢失原始文件'),
        ],
      ),
    ]);
  }

  Widget _buildTargetStep(BuildContext context) {
    final target = _targetDir?.trim() ?? '';
    final conflicts = _targetDirConflictsWithSource;
    return _stepColumn(context, <Widget>[
      _stepTitle(context, '本应用的下载目录设哪里？'),
      _paragraph(
        context,
        '这是最终归宿：匹配完成之后，漫画才会移到这里。'
            '暂存区只负责让已下载页先看到条目。',
      ),
      _panel(
        context,
        icon: Icons.compare_arrows,
        title: '当前 → 新位置',
        children: <Widget>[
          _paragraph(context, '当前本应用下载目录：', secondary: false),
          _pathExample(context, _currentDownloadDir),
          const SizedBox(height: 6),
          Center(
            child: Icon(
              Icons.arrow_downward,
              size: 18,
              color: Theme.of(context).colorScheme.primary,
            ),
          ),
          const SizedBox(height: 6),
          _paragraph(context, '新的下载目录：', secondary: false),
          if (target.isEmpty)
            _paragraph(context, '尚未选择。', secondary: false)
          else
            _pathExample(context, target),
        ],
      ),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          key: const ValueKey('import-guide-browse-target'),
          onPressed: _chooseTargetDir,
          icon: const Icon(Icons.folder_open, size: 18),
          label: Text(target.isEmpty ? '浏览选择'.tl : '重新选择'.tl),
        ),
      ),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          key: const ValueKey('import-guide-open-download-guide-tutorial'),
          onPressed: () => _openDownloadDirectoryGuide(4),
          icon: const Icon(Icons.help_outline, size: 18),
          label: Text('看不懂？看选择指引'.tl),
        ),
      ),
      if (conflicts)
        _notice(
          context,
          '不能和 venera 下载目录选同一个位置，请换一个目录。',
          error: true,
        )
      else if (target.isEmpty)
        _notice(context, '必须选一个与 venera 下载根不同的目录。')
      else
        _notice(context, '与 venera 下载根不同，可以继续。', positive: true),
      const SizedBox(height: 4),
      _paragraph(
        context,
        '设置失败时本流程不会中断：结果页会给出提示，你可以稍后再到设置里改。',
      ),
    ]);
  }

  /// 三选：搬 / 不搬 / 以后再说（89 §15.9；只对「连同下载目录」出现）。
  ///
  /// 选「搬」时明确提示：搬走的是 venera 原目录里的文件，原应用里可能显示空白。
  Widget _buildMoveChoiceStep(BuildContext context) {
    final theme = Theme.of(context);
    final choice = _moveChoice;
    return _stepColumn(context, <Widget>[
      _stepTitle(context, '下载好的作品要搬到本应用下载目录吗？'),
      _paragraph(
        context,
        '选「搬」：导入完成后会把已经匹配到来源的作品从 venera 原下载目录'
            '「移」到本应用下载目录，之后本应用里就能直接当已下载作品看。',
      ),
      _optionCard(
        context,
        key: const ValueKey('import-guide-move-move'),
        icon: Icons.drive_file_move_outline,
        title: '搬',
        subtitle: '导入完成后自动搬到本应用下载目录；可以看进度、随时取消。',
        selected: choice == VeneraImportMoveChoice.move,
        onTap: () => _selectMoveChoice(VeneraImportMoveChoice.move),
      ),
      const SizedBox(height: 8),
      _optionCard(
        context,
        key: const ValueKey('import-guide-move-keep'),
        icon: Icons.folder_outlined,
        title: '不搬',
        subtitle: '作品留在 venera 原下载目录里，不移动任何文件。',
        selected: choice == VeneraImportMoveChoice.keep,
        onTap: () => _selectMoveChoice(VeneraImportMoveChoice.keep),
      ),
      const SizedBox(height: 8),
      _optionCard(
        context,
        key: const ValueKey('import-guide-move-later'),
        icon: Icons.schedule_outlined,
        title: '以后再说',
        subtitle: '先不搬；之后可以在「已匹配」页点「全部搬到本应用下载目录」。',
        selected: choice == VeneraImportMoveChoice.later,
        onTap: () => _selectMoveChoice(VeneraImportMoveChoice.later),
      ),
      if (choice == VeneraImportMoveChoice.move)
        Container(
          key: const ValueKey('import-guide-move-warning'),
          margin: const EdgeInsets.only(top: 12),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: theme.colorScheme.errorContainer,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                Icons.warning_amber_rounded,
                size: 18,
                color: theme.colorScheme.onErrorContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '搬到本应用下载目录后，venera 原应用里将不再显示这些已下载'
                  '条目（可能显示为空白）。'.tl,
                  key: const ValueKey('import-guide-move-warning-text'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onErrorContainer,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        ),
    ]);
  }

  void _selectMoveChoice(VeneraImportMoveChoice choice) {
    if (_moveChoice == choice) return;
    setState(() {
      _clearError();
      _moveChoice = choice;
    });
    unawaited(_persistMoveChoice(choice));
  }

  /// 记下三选结果（尽力而为：写不进 prefs 不影响导入与搬迁）。
  Future<void> _persistMoveChoice(VeneraImportMoveChoice choice) async {
    try {
      await saveVeneraImportMoveChoice(choice);
    } catch (_) {
      // 忽略：选择只是偏好，流程不依赖它读回。
    }
  }

  // ── 执行 ────────────────────────────────────────────────────────────────

  Future<void> _beginRun() async {
    // 最后一步的「开始导入」不受 canAdvance 控制（见 [_errorText]），
    // 必填项缺失时拦在原地并给出提示，绝不带着空数据进入执行。
    final blocked = _blockingReason();
    if (blocked != null) {
      setState(() => _errorText = blocked);
      return;
    }
    setState(() {
      _errorText = null;
      _running = true;
      _completed = false;
      _returnToFinishStep = false;
      _result = null;
      _runWarnings = const <String>[];
      _stage = '准备中…';
      _done = 0;
      _total = 0;
      _covered = 0;
      _uncovered = 0;
      _stagingBuilt = false;
      _decodedPackage = null;
      _manualDownloadListSelection = null;
    });
    // 网络闸门里用户点「取消」→ 中止导入：不写库、不进入结果页，回到选择
    // 阶段的最后一步（「开始导入」），已选内容 / 已解码的数据都保留着。
    var cancelled = false;
    try {
      cancelled = !(await _executeImport());
    } catch (error) {
      // 正常路径由 _executeImport 逐步降级；这里兜底它自身抛出的意外，
      // 保证结果页一定出现，不会把用户永远卡在「执行中」整屏。
      if (mounted) {
        setState(() {
          _runWarnings = <String>[
            ..._runWarnings,
            '导入流程异常中止：$error',
          ];
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _running = false;
          _completed = !cancelled;
          if (cancelled) {
            _returnToFinishStep = true;
            _errorText = '已取消导入：网络不可用，未开始导入。';
          }
        });
      }
    }
    if (!cancelled) {
      await _maybeStartMoveAfterImport();
      // 124 §124.16：venera · 连同下载目录 · 暂存库建成且导入成功 → 进
      // 「更新信息 + 匹配」进度页（没找到已下载清单夹时先进选夹页）。
      if (mounted) await _openPostImportFlowIfNeeded();
    }
  }

  /// 引导里选了「搬」：导入完成后启动搬迁控制器并进入进度页（89 §15.9 / T7）。
  ///
  /// 只在 venera · 连同下载目录 · `_moveChoice == move` 时执行；「不搬」/「以后再说」
  /// 不启动、不跳页。没有可搬条目时也会进进度页 —— `start()` 会立刻以 0 条结束并
  /// 显示「没有可搬的条目」，用户不用额外操作。
  Future<void> _maybeStartMoveAfterImport() async {
    if (!mounted) return;
    if (_kind != ImportPackageKind.venera ||
        _mode != VeneraImportMode.withDownloadDir ||
        _moveChoice != VeneraImportMoveChoice.move) {
      return;
    }
    final source = _sourceDir?.trim() ?? '';
    final target = _targetDir?.trim() ?? '';
    if (source.isEmpty || target.isEmpty) return;
    final controller = widget.moveController ?? VeneraMoveController.instance;
    final builder = widget.moveProgressPageBuilder ??
        (BuildContext context) => VeneraMoveProgressPage(controller: controller);
    // 先启动（start 开头的 running 状态是同步设置的），页面一打开就显示进度。
    unawaited(controller.start(stagingRoot: source, targetRoot: target));
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: builder),
    );
  }

  /// 导入完成后的「更新信息 + 匹配」收尾（124 §124.16）。
  ///
  /// 只对 venera · 连同下载目录 · 暂存库建成 · 导入成功生效；其余（原项目 /
  /// dataOnly / 暂存库失败 / 导入失败）仍停在原结果页。
  ///
  /// 进页前按根读一次已保存的手动选择（与结果页手动选夹写的是同一个 prefs）：
  /// - outcome == missing 且没选过 → 先出「手选收藏夹」一页（可跳过直接匹配）；
  /// - 已手动选过（包内夹 / 匹配页设的本地夹）或自动认领到 → 直接进进度页。
  ///
  /// 进度页「完成」pop(true) → 连导入页一起关（回设置页）；系统返回 / 返回按钮
  /// pop(false) → 留在本结果页（仍可看清单 / 手动选夹）。
  Future<void> _openPostImportFlowIfNeeded() async {
    if (!mounted) return;
    if (_kind != ImportPackageKind.venera ||
        _mode != VeneraImportMode.withDownloadDir ||
        !_stagingBuilt ||
        !(_result?.ok ?? false)) {
      return;
    }
    final root = normalizeVeneraMatchRoot(_sourceDir ?? '');
    if (root.isEmpty) return;

    final package = _decodedPackage;
    final options = <VeneraDownloadListFolderOption>[
      if (package != null)
        for (final folder in package.folders)
          if (folder.name.trim().isNotEmpty)
            VeneraDownloadListFolderOption(
              folderName: folder.name.trim(),
              entryCount: folder.items.length,
            ),
    ];
    VeneraManualDownloadListSelection? manual;
    try {
      manual = await loadVeneraManualDownloadListSelection(rootPath: root);
    } catch (_) {
      manual = null;
    }
    if (!mounted) return;
    final outcome = _result?.veneraDownloadListOutcome ??
        VeneraDownloadListOutcome.skipped;
    final autoFolder = outcome == VeneraDownloadListOutcome.matched
        ? (_result?.veneraDownloadList?.folderName.trim() ?? '')
        : '';
    final savedFolder = manual?.folderName.trim() ?? '';

    final builder = widget.postImportPageBuilder ??
        (BuildContext context) => VeneraPostImportPage(
              rootPath: root,
              outcome: outcome,
              folderOptions: options,
              autoFolderName: autoFolder.isEmpty ? null : autoFolder,
              initialFolderName: savedFolder.isEmpty ? null : savedFolder,
              updateRunner: widget.postImportUpdateRunner,
              matchRunner: widget.postImportMatchRunner,
              store: widget.postImportStore,
              precheckProbe: widget.postImportPrecheckProbe,
              folderPicker: widget.postImportFolderPicker,
              matchManagementPageBuilder: widget.matchManagementPageBuilder,
            );
    final finished = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(builder: builder),
    );
    if (!mounted) return;
    if (finished == true) {
      Navigator.of(context).pop();
    }
  }

  /// 按类型执行导入。每一步独立降级：单步失败只记 warning，其余步骤照做。
  ///
  /// 返回 false = 用户在「网络不可用」暂停框里点了「取消」→ 中止导入
  /// （后续步骤一概不做；已选内容与已解码的数据仍保留在页面状态里）。
  Future<bool> _executeImport() async {
    final packagePath = _packagePath?.trim() ?? '';
    if (packagePath.isEmpty) {
      _runWarnings = const <String>['没有选择数据包，未执行导入'];
      return true;
    }

    final kind = _kind ?? ImportPackageKind.originalProject;
    final warnings = <String>[];
    UserDataTransferResult? result;

    if (kind == ImportPackageKind.originalProject) {
      _setStage('导入数据…');
      try {
        final importer =
            widget.importOriginalProject ?? UserDataTransfer.import;
        result = await importer(packagePath);
      } catch (error) {
        warnings.add('导入数据失败：$error');
      }
    } else {
      // 1. 解码包（只服务「连同下载目录」的覆盖判定；失败仍继续导入包内数据）。
      VeneraPackage? package;
      _setStage('读取数据包…');
      try {
        final reader = widget.readPackageBytes ?? _readPackageBytes;
        final bytes = await reader(packagePath);
        final decoder = widget.decodeVenera ?? decodeVeneraPackage;
        final decoded = await decoder(bytes);
        package = decoded;
        _decodedPackage = decoded;
        warnings.addAll(decoded.warnings);
      } catch (error) {
        warnings.add('读取数据包失败（包内数据仍会尝试导入）：$error');
      }

      // 2. 网络可用性闸门（124 §124.14）——必须赶在「导入包内数据…」之前。
      //
      // 用户 2026-12-26 真机：断网 / 没开代理时「导入包内数据」之后的
      // 「匹配已下载作品…」等联网步骤会白跑一堆失败。这里先探一次公开站点
      // （Pixiv 首页首选，nhentai / e-hentai 备用；拿到任意 HTTP 响应即算
      // 网络通，含 403 / CF 挑战）；不通就停在暂停框，等用户开代理 / 网络后
      // 点「继续」重探；点「取消」则中止导入（不进入「导入包内数据…」及之后
      // 的步骤）。
      //
      // ⚠️ 只有「连同下载目录」（withDownloadDir）才需要：它导入后还要建暂存
      // 库、匹配已下载作品、准备匹配列表等联网步骤；「仅导入数据」（dataOnly）
      // 只写包内数据、不联网，直接走原流程、不弹任何网络提示。
      final needsNetworkCheck =
          (_mode ?? VeneraImportMode.dataOnly) ==
              VeneraImportMode.withDownloadDir;
      if (needsNetworkCheck) {
        _setStage('检查网络可用性…');
        final networkReady = await _waitForNetworkAvailable();
        if (!networkReady) {
          return false;
        }
      }

      // 3. 包内数据（收藏 / 历史 / 图片收藏 / Cookie / 账号）。
      _setStage('导入包内数据…');
      try {
        final importer = widget.importVeneraPackage ?? _importVeneraPackage;
        result = await importer(
          packagePath,
          guideSaidHasDownloadList: _guideSaidHasDownloadList ?? false,
          modeProcessesDownloads: _mode == VeneraImportMode.withDownloadDir,
        );
      } catch (error) {
        warnings.add('导入包内数据失败：$error');
      }

      // 4. 连同下载目录。
      if ((_mode ?? VeneraImportMode.dataOnly) ==
          VeneraImportMode.withDownloadDir) {
        warnings.addAll(await _importDownloadDirectory(package: package));
      }
    }

    // 导入内容已经落库：先刷新应用级监听者，设置页 / 来源列表不该等用户手动
    // 重进才更新。刷新失败不改变导入结果。
    if (result?.ok ?? false) {
      _notifyImportApplied(kind);
    }

    if (!mounted) return true;
    setState(() {
      _result = result;
      _runWarnings = List<String>.unmodifiable(warnings);
    });
    return true;
  }

  /// 生产实现的「读包字节」。
  Future<Uint8List> _readPackageBytes(String path) =>
      File(path).readAsBytes();

  /// 「连同下载目录」分支：暂存库 → 记住暂存位置 → 应用本应用下载目录。
  ///
  /// 返回需要展示的降级信息。每一步独立 try/catch：导入类操作不该因为单个
  /// 环节失败把用户拦在半路，失败记 warning，其余步骤照做，结果页统一展示。
  ///
  /// 硬前提只有「解码出 package」：没有它无法判定覆盖，跳过暂存库但仍会尝试
  /// 设置本应用下载目录（用户选的归宿不该跟着一起放弃）。
  Future<List<String>> _importDownloadDirectory({
    required VeneraPackage? package,
  }) async {
    final warnings = <String>[];
    final sourceDir = _sourceDir?.trim() ?? '';
    final targetDir = _targetDir?.trim() ?? '';

    // 89 §15 T4：`.nomedia` 护栏——venera 下载根 + 本应用下载目录，初次选定后
    // 检查一次（已有不动；目录存在但写不进才记 warning，不阻断导入）。
    for (final dir in <String>[sourceDir, targetDir]) {
      if (dir.isEmpty) continue;
      if (!Directory(dir).existsSync()) continue;
      if (!ensureNoMediaInRootSync(dir)) {
        warnings.add('未能写入 .nomedia（目录不可写？）：$dir');
      }
    }

    if (sourceDir.isEmpty) {
      warnings.add('没有选择 venera 下载目录，已跳过暂存库构建');
    } else if (package == null) {
      warnings.add('数据包解码失败，无法判定覆盖情况，已跳过暂存库构建');
    } else {
      _setStage('匹配已下载作品…');
      Map<String, VeneraCoveredItem> coverageIndex =
          const <String, VeneraCoveredItem>{};
      try {
        coverageIndex = buildVeneraCoverageIndex(package);
      } catch (error) {
        warnings.add('匹配已下载作品失败：$error');
      }

      _setStage('生成暂存库…');
      try {
        final builder = widget.buildVeneraStaging ?? VeneraImportStaging.build;
        final staging = await builder(
          rootPath: sourceDir,
          coverageIndex: coverageIndex,
          onProgress: (done, total) {
            if (!mounted) return;
            setState(() {
              _done = done;
              _total = total;
            });
          },
        );
        if (!mounted) return warnings;
        setState(() {
          _covered = staging.covered;
          _uncovered = staging.uncovered;
          _stagingBuilt = true;
          _done = staging.total;
          _total = staging.total;
        });
        warnings.addAll(staging.warnings);
      } catch (error) {
        warnings.add('生成暂存库失败：$error');
      }

      if (_stagingBuilt) {
        _setStage('记住暂存位置…');
        try {
          final preferences = await SharedPreferences.getInstance();
          await preferences.setString(kVeneraStagingRootPrefsKey, sourceDir);
        } catch (error) {
          warnings.add('记录暂存位置失败：$error');
        }

        // 89 §14.3.5-1 / T6.3：staging 成功后把覆盖基线同步进匹配队列。
        // 失败只记 warning（不阻断导入；之后打开匹配页会 warm-up 重试）。
        _setStage('准备匹配列表…');
        try {
          final sync =
              widget.syncMatchAfterStaging ?? _syncVeneraMatchAfterStaging;
          await sync(rootPath: sourceDir, coverageIndex: coverageIndex);
        } catch (error) {
          warnings.add('准备匹配列表失败（可稍后在「venera 导入管理」里刷新重试）：$error');
        }
      }
    }

    if (targetDir.isEmpty) {
      warnings.add('没有选择本应用下载目录，已跳过设置');
    } else if (_normalizeDir(targetDir) != _normalizeDir(sourceDir)) {
      _setStage('设置本应用下载目录…');
      // 下面要把 State 的 context 交给「应用下载目录」链路（它内部会弹权限
      // 对话框）。显式守卫一次，既满足 lint，也避免页面已被用户离开后仍拿
      // 失效 context 去弹对话框。
      if (!mounted) return warnings;
      try {
        final applier = widget.applyDownloadRoot ??
            (BuildContext context, String path) =>
                applyDownloadRootFromGuide(context, path);
        final applied = await applier(context, targetDir);
        if (!applied) {
          warnings.add('本应用下载目录设置失败；可稍后到设置里重试');
        }
      } catch (error) {
        warnings.add('设置本应用下载目录失败：$error');
      }
    }

    return warnings;
  }

  /// 切换阶段文案，并把上一阶段的确定进度收回（0 / 0 = 不确定进度条）。
  void _setStage(String stage) {
    if (!mounted) return;
    setState(() {
      _stage = stage;
      _done = 0;
      _total = 0;
    });
  }

  /// 导入前的网络可用性闸门（124 §124.14）：探针不通就停在暂停框，等用户
  /// 打开代理 / 网络后点「继续」重探；点「取消」返回 false → 中止导入。
  ///
  /// 探针循环由 [runNetworkReachabilityGate] 统一负责；widget 测试注入
  /// [ImportGuidePage.networkReachabilityProbe]（FakeAsync 里不能走真实 HTTP）。
  Future<bool> _waitForNetworkAvailable() {
    final probe =
        widget.networkReachabilityProbe ?? defaultNetworkReachabilityProbe;
    return runNetworkReachabilityGate(
      probe: probe,
      onUnavailable: _showNetworkUnavailableDialog,
    );
  }

  /// 「网络不可用」暂停框：点「继续」→ true（重新探针）；点「取消」/ 返回键
  /// → false（中止导入）。不随点外面关闭，避免误触把导入当成取消了。
  Future<bool> _showNetworkUnavailableDialog() async {
    if (!mounted) return false;
    final retry = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        return AlertDialog(
          key: const ValueKey('import-guide-network-unavailable-dialog'),
          icon: Icon(Icons.wifi_off_rounded, color: theme.colorScheme.error),
          title: Text('网络不可用'.tl),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '导入已暂停：当前访问不了 Pixiv / Nhentai / E-Hentai 等站点，'
                  '看起来是网络断了或代理还没打开。',
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
                ),
                const SizedBox(height: 8),
                Text(
                  '请打开代理或检查网络后点「继续」重试；'
                  '网络恢复前不会进入「导入包内数据…」及之后的步骤。',
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
                ),
                const SizedBox(height: 8),
                Text(
                  '点「取消」将中止本次导入；已选的数据包和选项都会保留，'
                  '之后可以重新点「开始导入」。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: const ValueKey('import-guide-network-cancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text('取消'.tl),
            ),
            FilledButton(
              key: const ValueKey('import-guide-network-continue'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text('继续'.tl),
            ),
          ],
        );
      },
    );
    return retry == true;
  }

  /// 导入成功后的应用级刷新（与既有「导入用户数据」对话框同一套收尾语义）。
  void _notifyImportApplied(ImportPackageKind kind) {
    try {
      if (kind == ImportPackageKind.originalProject) {
        // `.picadata` 会写设置；`.venera` 只写收藏 / 历史 / 凭据，不广播设置变更。
        App.notifyDisplaySettingsChanged();
      }
      ComicSource.notifyAvailabilityChanged();
      App.updater?.call();
    } catch (_) {
      // 通知只是显示刷新；失败不能把已经成功的导入标成失败。
    }
  }

  // ── 执行中 / 结果（整页，不复用引导骨架） ───────────────────────────────

  Widget _buildRunningPage(BuildContext context) {
    final theme = Theme.of(context);
    final total = _total;
    final progress = total > 0 ? (_done / total).clamp(0.0, 1.0) : null;
    final stage = _stage.trim().isEmpty ? '准备中…' : _stage;
    return PopScope(
      // 导入是写库操作：执行中不允许用系统返回离开，避免看起来「取消了」
      // 而实际还在后台写。
      canPop: false,
      child: Scaffold(
        backgroundColor: theme.colorScheme.surfaceContainerLow,
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  key: const ValueKey('import-guide-running'),
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Icon(
                      Icons.cloud_sync_outlined,
                      size: 56,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      '正在导入…'.tl,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      stage.tl,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 20),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        key: const ValueKey('import-guide-progress'),
                        value: progress,
                        minHeight: 8,
                      ),
                    ),
                    if (total > 0) ...<Widget>[
                      const SizedBox(height: 8),
                      Text(
                        '已完成 $_done / $total',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                    const SizedBox(height: 20),
                    Text(
                      '导入过程中请不要退出应用。'.tl,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 结果页「看看匹配进度」→ 匹配队列管理页（同一套外壳与入口）。
  ///
  /// 返回后按 prefs 刷新「手动选择的已下载清单」展示：匹配页里可能更换 / 清除了
  /// 选择（本页选的包内夹也可能被换成匹配页选的本地夹），展示不应停在旧值。
  Future<void> _openMatchProgress(BuildContext context) async {
    final builder = widget.matchManagementPageBuilder ??
        (BuildContext context) => const VeneraImportManagementPage();
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: builder),
    );
    if (!mounted) return;
    final root = normalizeVeneraMatchRoot(_sourceDir ?? '');
    if (root.isEmpty) return;
    final latest = await loadVeneraManualDownloadListSelection(rootPath: root);
    if (!mounted) return;
    final current = _manualDownloadListSelection;
    if (latest?.folderName == current?.folderName &&
        latest?.entryCount == current?.entryCount &&
        latest?.source == current?.source &&
        latest?.rootPath == current?.rootPath) {
      return;
    }
    setState(() => _manualDownloadListSelection = latest);
  }

  /// 结果页 missing 时的手动选夹：候选来自导入包内收藏夹（`package.folders`）。
  ///
  /// 选定 = 把这个夹当「已下载清单」：显示「手动选择的已下载清单：<夹名>（N 条）」，
  /// 并写 SharedPreferences（按暂存根隔离；随后打开的匹配页会读到并展示）。
  ///
  /// 这里**只展示 + 保存，不动匹配 / 线索**：导入期 `buildVeneraCoverageIndex`
  /// 已把包内所有收藏夹条目写进覆盖索引，包内选夹不影响线索是否成立（89 §14.14）。
  /// 没有暂存根（没有可绑定的选择）时拒绝保存并提示先完成导入。
  ///
  /// 当前选择若是匹配页设的本地夹（`source=local`）：入口已隐藏，这里再兜底
  /// 拒绝——若从这里改选包内夹，只会覆盖 prefs、不动匹配页的线索与快照。
  Future<void> _chooseManualDownloadListFolder() async {
    final current = _manualDownloadListSelection;
    if (current != null &&
        current.source != veneraManualDownloadListSourcePackage) {
      _showHint('这个选择是在匹配页设置的；要更换或清除，请回匹配页操作。');
      return;
    }
    final rootPath = normalizeVeneraMatchRoot(_sourceDir ?? '');
    if (rootPath.isEmpty) {
      _showHint('还没有导入记录，先完成一次导入再手动选择收藏夹');
      return;
    }
    final package = _decodedPackage;
    final options = <VeneraDownloadListFolderOption>[
      if (package != null)
        for (final folder in package.folders)
          if (folder.name.trim().isNotEmpty)
            VeneraDownloadListFolderOption(
              folderName: folder.name.trim(),
              entryCount: folder.items.length,
            ),
    ];
    final picked = await showVeneraDownloadListFolderPicker(
      context,
      options: options,
      currentFolderName: _manualDownloadListSelection?.folderName,
      description: '从导入包的收藏夹里选一个，把它当作「已下载清单」。',
    );
    if (picked == null || !mounted) return;
    // 选夹期间页面状态可能变过：重新校验根，不存空根。
    final latestRoot = normalizeVeneraMatchRoot(_sourceDir ?? '');
    if (latestRoot != rootPath) {
      _showHint('导入位置已变化，请重新选择收藏夹');
      return;
    }
    final selection = VeneraManualDownloadListSelection(
      rootPath: rootPath,
      folderName: picked.folderName,
      entryCount: picked.entryCount,
      source: veneraManualDownloadListSourcePackage,
    );
    setState(() => _manualDownloadListSelection = selection);
    try {
      await saveVeneraManualDownloadListSelection(selection);
    } catch (error) {
      if (!mounted) return;
      _showHint('记录手动选择失败：$error');
    }
  }

  /// 清除引导结果页的手动选夹（89 §14.14）。
  ///
  /// 本页选的是包内夹（`source=package`），从不动线索，所以只需删 prefs + 清展示。
  /// 若 prefs 已被匹配页改成别的选择（如本地夹），不删它，改为按 prefs 刷新展示
  /// ——本地夹选择对应的线索回滚由匹配页的「清除」负责（那里才有同步与备份）。
  Future<void> _clearManualDownloadListSelection() async {
    final selection = _manualDownloadListSelection;
    // 引导页只管理自己选的包内夹；本地夹选择的线索回滚在匹配页做。
    if (selection == null ||
        selection.source != veneraManualDownloadListSourcePackage) {
      return;
    }
    final root = normalizeVeneraMatchRoot(_sourceDir ?? '');
    bool removed;
    try {
      removed = await clearVeneraManualDownloadListSelection(
        rootPath: root,
        folderName: selection.folderName,
        source: selection.source,
      );
    } catch (error) {
      if (mounted) _showHint('清除手动选择失败：$error');
      return;
    }
    if (!mounted) return;
    if (removed) {
      setState(() => _manualDownloadListSelection = null);
      _showHint('已清除手动选择');
      return;
    }
    final latest = root.isEmpty
        ? null
        : await loadVeneraManualDownloadListSelection(rootPath: root);
    if (!mounted) return;
    setState(() => _manualDownloadListSelection = latest);
  }

  /// 结果页「已下载清单」面板（89 §14.14）。
  ///
  /// - matched → 「已认领已下载清单 N 条（收藏夹「<名>」）」；
  /// - missing → 89 §3.1 提示 +「手动选择收藏夹」入口（包内夹可选）；
  /// - skipped / notApplicable → 返回 null（不显示）。
  Widget? _buildDownloadListPanel(
    BuildContext context,
    VeneraDownloadListOutcome outcome,
  ) {
    final theme = Theme.of(context);
    final manual = _manualDownloadListSelection;
    // 匹配页设的本地夹选择：线索 / 快照都在匹配页那边，这里只展示+指路，
    // 不再给「手动选择收藏夹」入口（否则改选包内夹会覆盖 prefs 却不动线索，
    // 引导页的「清除」又只删 prefs → 线索残留、快照成孤儿；89 §14.14）。
    final lockedInMatchPage =
        manual != null && manual.source != veneraManualDownloadListSourcePackage;
    final children = <Widget>[];
    if (outcome == VeneraDownloadListOutcome.matched) {
      final folderName = _result?.veneraDownloadList?.folderName.trim() ?? '';
      final entryCount = _result?.veneraDownloadListEntryCount ?? 0;
      children.add(
        Text(
          folderName.isEmpty
              ? '已认领已下载清单 $entryCount 条'
              : '已认领已下载清单 $entryCount 条（收藏夹「$folderName」）',
          key: const ValueKey('import-guide-download-list-matched'),
          style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
        ),
      );
    } else if (outcome == VeneraDownloadListOutcome.missing) {
      children.add(
        Text(
          '没找到 $veneraDownloadListFolderName 这个收藏夹，名字对不对？'
          '还是没把已下载加进去？',
          key: const ValueKey('import-guide-download-list-missing'),
          style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
        ),
      );
      children.add(const SizedBox(height: 8));
      if (!lockedInMatchPage) {
        children.add(
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              key: const ValueKey('import-guide-download-list-manual'),
              onPressed: _chooseManualDownloadListFolder,
              icon: const Icon(Icons.folder_special_outlined, size: 18),
              label: Text('手动选择收藏夹'.tl),
            ),
          ),
        );
      }
    } else {
      return null;
    }
    if (manual != null) {
      children.add(const SizedBox(height: 8));
      children.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Expanded(
              child: Text(
                '手动选择的已下载清单：${manual.folderName}'
                '（${manual.entryCount} 条）',
                key: const ValueKey(
                  'import-guide-download-list-manual-selected',
                ),
                style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
              ),
            ),
            if (manual.source == veneraManualDownloadListSourcePackage)
              TextButton(
                key: const ValueKey('import-guide-download-list-manual-clear'),
                onPressed: _clearManualDownloadListSelection,
                child: Text('清除'.tl),
              ),
          ],
        ),
      );
      if (manual.source != veneraManualDownloadListSourcePackage) {
        children.add(
          Text(
            '这个选择是在匹配页设置的；要更换或清除，请回匹配页操作。',
            key: const ValueKey('import-guide-download-list-manual-elsewhere'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        );
      }
    }
    return _panel(
      context,
      icon: Icons.playlist_add_check_circle_outlined,
      title: '已下载清单',
      children: children,
    );
  }

  Widget _buildResultPage(BuildContext context) {
    final theme = Theme.of(context);
    final result = _result;
    final ok = result?.ok ?? false;
    final rawMessage = result?.message.trim() ?? '';
    final message = rawMessage.isNotEmpty
        ? rawMessage
        : (ok ? '导入已完成' : '导入没有完成');
    final title = (ok ? '导入完成' : '导入失败').tl;

    // result.warnings 与执行期自己记的 warning 合并去重：两处可能重复同一条
    //（例如导入器已经回报「分组元数据缺失」）。
    final warnings = <String>[];
    for (final line in <String>[...?result?.warnings, ..._runWarnings]) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || warnings.contains(trimmed)) continue;
      warnings.add(trimmed);
    }
    final details = result?.details ?? const <String>[];
    final downloadListOutcome = result?.veneraDownloadListOutcome ??
        VeneraDownloadListOutcome.skipped;
    final downloadListPanel = _kind == ImportPackageKind.venera
        ? _buildDownloadListPanel(context, downloadListOutcome)
        : null;

    return Scaffold(
      backgroundColor: theme.colorScheme.surfaceContainerLow,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560, maxHeight: 620),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
              child: Material(
                color: theme.colorScheme.surface,
                elevation: 1,
                borderRadius: BorderRadius.circular(16),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  key: const ValueKey('import-guide-result'),
                  children: <Widget>[
                    Expanded(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            // 124 §124.16：✓ 图标从「居中单独占一行」挪到标题左侧同行 —
                            // 降低结果页头部高度；标题仍居中。
                            Center(
                              child: Row(
                                key: const ValueKey(
                                  'import-guide-result-header',
                                ),
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  Icon(
                                    ok
                                        ? Icons.check_circle_outline
                                        : Icons.error_outline,
                                    key: const ValueKey(
                                      'import-guide-result-icon',
                                    ),
                                    size: 40,
                                    color: ok
                                        ? theme.colorScheme.primary
                                        : theme.colorScheme.error,
                                  ),
                                  const SizedBox(width: 10),
                                  Flexible(
                                    child: Text(
                                      title,
                                      key: const ValueKey(
                                        'import-guide-result-title',
                                      ),
                                      style: theme.textTheme.headlineSmall
                                          ?.copyWith(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            // 与标题完全相同的 message（venera 导入成功时就是
                            // 「导入完成」）不再单独占一行，避免重复副标题；有额外
                            // 信息的 message（原项目「导入完成（N 项）」/ 失败原因）
                            // 照旧显示（124 §124.16）。
                            if (message.tl != title) ...<Widget>[
                              const SizedBox(height: 8),
                              Center(
                                child: Text(
                                  message.tl,
                                  key: const ValueKey(
                                    'import-guide-result-message',
                                  ),
                                  textAlign: TextAlign.center,
                                  style: theme.textTheme.bodyLarge?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                            if (downloadListPanel != null) ...<Widget>[
                              const SizedBox(height: 16),
                              downloadListPanel,
                            ],
                            if (_stagingBuilt) ...<Widget>[
                              const SizedBox(height: 16),
                              _panel(
                                context,
                                icon: Icons.inventory_2_outlined,
                                title: '已下载',
                                children: <Widget>[
                                  Text(
                                    '已覆盖 $_covered 条'
                                            '（会显示在已下载页，来源带「-缺」）'
                                        .tl,
                                    key: const ValueKey(
                                      'import-guide-result-covered',
                                    ),
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      height: 1.5,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    '未覆盖 $_uncovered 条'
                                            '（在工具页「venera 导入管理」里查看）'
                                        .tl,
                                    key: const ValueKey(
                                      'import-guide-result-uncovered',
                                    ),
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      height: 1.5,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Align(
                                    alignment: Alignment.centerLeft,
                                    child: OutlinedButton.icon(
                                      key: const ValueKey(
                                        'import-guide-result-match',
                                      ),
                                      onPressed: () =>
                                          _openMatchProgress(context),
                                      icon: const Icon(
                                        Icons.tune_rounded,
                                        size: 18,
                                      ),
                                      label: Text('看看匹配进度'.tl),
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                ],
                              ),
                            ],
                            if (details.isNotEmpty) ...<Widget>[
                              const SizedBox(height: 4),
                              _panel(
                                context,
                                icon: Icons.receipt_long_outlined,
                                title: '导入明细',
                                children: <Widget>[
                                  for (final line in details)
                                    _bullet(context, line),
                                ],
                              ),
                            ],
                            if (warnings.isNotEmpty) ...<Widget>[
                              _panel(
                                context,
                                icon: Icons.warning_amber_rounded,
                                title: '需要注意',
                                children: <Widget>[
                                  for (final line in warnings)
                                    _bullet(context, line),
                                ],
                              ),
                            ],
                            const SizedBox(height: 8),
                          ],
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                      child: SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          key: const ValueKey('import-guide-result-finish'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(0, 48),
                          ),
                          onPressed: () => Navigator.of(context).pop(),
                          child: Text('完成'.tl),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ── 布局小工具（与 71 号引导同一套排版语言） ─────────────────────────────

  Widget _stepColumn(BuildContext context, List<Widget> children) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }

  Widget _stepTitle(BuildContext context, String title) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(
        title.tl,
        style: theme.textTheme.headlineSmall?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _paragraph(
    BuildContext context,
    String text, {
    bool secondary = true,
  }) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(
        text.tl,
        style: theme.textTheme.bodyLarge?.copyWith(
          height: 1.6,
          color: secondary ? theme.colorScheme.onSurfaceVariant : null,
        ),
      ),
    );
  }

  Widget _bullet(BuildContext context, String text) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 6, right: 8),
            child: Icon(Icons.circle, size: 6, color: theme.colorScheme.primary),
          ),
          Expanded(
            child: Text(
              text.tl,
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
            ),
          ),
        ],
      ),
    );
  }

  /// 带底色的说明块（图标 + 标题 + 内容）。
  Widget _panel(
    BuildContext context, {
    required IconData icon,
    required String title,
    required List<Widget> children,
  }) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(icon, size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title.tl,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    );
  }

  /// 路径展示：长路径不折行，横向可滚动（小屏 + 大字号时不会撑破布局）。
  Widget _pathExample(BuildContext context, String path) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Text(
          path,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontFamily: 'monospace',
            color: theme.colorScheme.onSurface,
          ),
        ),
      ),
    );
  }

  /// 二选一的大卡片：左侧单选圈 + 图标 + 标题 + 说明。
  Widget _optionCard(
    BuildContext context, {
    required Key key,
    required IconData icon,
    required String title,
    required String subtitle,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    return Material(
      key: key,
      color: selected
          ? theme.colorScheme.secondaryContainer
          : theme.colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                size: 20,
                color: selected
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 10),
              Padding(
                padding: const EdgeInsets.only(top: 1, right: 8),
                child: Icon(icon, size: 20, color: theme.colorScheme.primary),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title.tl,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle.tl,
                      style: theme.textTheme.bodySmall?.copyWith(height: 1.4),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 一行状态提示：错误 / 中性信息 / 正向确认三种色。
  Widget _notice(
    BuildContext context,
    String text, {
    bool error = false,
    bool positive = false,
  }) {
    final theme = Theme.of(context);
    final color = error
        ? theme.colorScheme.error
        : positive
            ? theme.colorScheme.primary
            : theme.colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              error
                  ? Icons.error_outline
                  : positive
                      ? Icons.check_circle_outline
                      : Icons.info_outline,
              size: 18,
              color: color,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text.tl,
              style: theme.textTheme.bodySmall?.copyWith(
                height: 1.4,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 默认的「staging 后同步匹配队列」实现：走生产单例库与真实写回器。
///
/// 失败向上抛，由调用方（`_importDownloadDirectory`）记 warning 并继续。
Future<void> _syncVeneraMatchAfterStaging({
  required String rootPath,
  required Map<String, VeneraCoveredItem> coverageIndex,
}) async {
  await VeneraMatchSyncer().syncFromStaging(
    rootPath: rootPath,
    coverageIndex: coverageIndex,
  );
}

/// 生产默认的 `.venera` 包内数据导入（补上 [VeneraPackageImporter] 要求的两个
/// 必填命名参数，直接走 [UserDataTransfer.importVenera]）。
Future<UserDataTransferResult> _importVeneraPackage(
  String packagePath, {
  required bool guideSaidHasDownloadList,
  required bool modeProcessesDownloads,
}) {
  return UserDataTransfer.importVenera(
    packagePath,
    guideSaidHasDownloadList: guideSaidHasDownloadList,
    modeProcessesDownloads: modeProcessesDownloads,
  );
}
