import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_favorites.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/pixiv_library_merge_history_barrier.dart';
import 'package:picakeep/foundation/source_type_index.dart';
import 'package:picakeep/foundation/user_data_transfer_venera.dart';
import 'package:picakeep/foundation/venera_download_list.dart';

/// venera `.venera` 包导入的执行器。
///
/// ## 为什么单独一个类，而不是 `UserDataTransfer._importLocked` 的分支
///
/// venera 包里的 `history.db` / `local_favorite.db` 是**它自己的表结构**，
/// 与原项目 PicaComic 的同名库不同（列名、主键、图片收藏的行粒度都不同），
/// 因此不能复用 `UserDataTransfer._importDatabase`。本类只负责
/// 「[VeneraPackage] → 本仓数据」这一段落库。
///
/// ## 边界
///
/// - **纯落库**：解码由 [decodeVeneraPackage] 完成，本类不碰 zip 字节。
/// - **单生态失败不拖垮整体**：每个生态独立 try/catch，失败记 warning 继续。
/// - **幂等**：收藏按 `(target, type)` 去重、历史按 `target` 条件写、
///   图片收藏用 `INSERT OR IGNORE`，重复导入不会产生重复行。
///
/// ## 返回值
///
/// 用本文件自己的 [VeneraImportOutcome]，不直接用 `UserDataTransferResult`：
/// 后者定义在 `user_data_transfer.dart`，若本文件反向 import 会形成循环依赖。
/// 转换由调用方（`UserDataTransfer.importVenera`）完成。
class VeneraImportService {
  VeneraImportService._();

  /// 自定义源安装接缝：默认 null 表示走 [JsSources.install] 的生产实现。
  ///
  /// 为什么留这个口子：安装分支（成功 / key 冲突 / 引擎失败）依赖真实 JS 引擎，
  /// 而 `flutter_test` 里没有原生引擎（插件注册不到），三条分支全都只能用
  /// 假实现验证。没有这个接缝，「冲突不覆盖」与「失败不中断」就只能靠读代码
  /// 保证——而那正是这次改动最容易出错的语义。
  ///
  /// ⚠️ 只允许测试写入；运行期恒为 null。测试用完必须复位（`tearDown` 里置 null），
  /// 否则会串到后面的用例。
  static JsSourceInstaller? installSourceForTesting;

  /// 执行一次完整导入。
  ///
  /// 整体失败（`ok == false`）只有三种：文件不存在 / 不是有效 zip /
  /// 解码后没有任何已知生态。其余情况一律 `ok == true` + warnings。
  ///
  /// ## 已下载清单认领（89 号计划 T4）
  ///
  /// [guideSaidHasDownloadList] / [modeProcessesDownloads] 来自导入引导页的两步选择；
  /// 两者都为 true 时才按名字认领 `PicaKeep-已下载` 收藏夹：
  ///
  /// - 认领**不中断导入**：缺夹只返回 [VeneraDownloadListOutcome.missing]，
  ///   由调用方决定怎么提示。任务书 §4.2 明确「不中断导入」；89 号 §3.1 写的是
  ///   「中断」，两处冲突，这里按任务书的语义表执行（导入是幂等的，重跑代价低，
  ///   而且夹缺失时用户最需要的是先拿到数据、再回头补夹重导）。
  /// - 认领结果不落库、不改收藏夹写入逻辑，只把条目引用带回 [VeneraImportOutcome]，
  ///   供匹配阶段使用。
  static Future<VeneraImportOutcome> import(
    String veneraPath, {
    bool guideSaidHasDownloadList = false,
    bool modeProcessesDownloads = false,
  }) async {
    final details = <String>[];
    final warnings = <String>[];

    final file = File(veneraPath);
    if (!await file.exists()) {
      return const VeneraImportOutcome(ok: false, message: '文件不存在');
    }

    final VeneraPackage package;
    try {
      package = await decodeVeneraPackage(await file.readAsBytes());
    } on FormatException catch (e) {
      return VeneraImportOutcome(
        ok: false,
        message: 'venera 包无法解压（不是有效的 zip 或已损坏）：$e',
      );
    }

    final knownKeyCount = package.histories.length +
        package.folders.length +
        package.imageFavorites.length +
        package.sourceData.length +
        // 只有自定义源的包（典型的「只想迁自定义源」）也必须能导入：
        // `.js` 是源本身，算可用内容。
        package.sourceScripts.length +
        (package.cookieBytes == null ? 0 : 1);
    if (knownKeyCount == 0) {
      return const VeneraImportOutcome(
        ok: false,
        message: '包里没有任何可导入的数据（缺少 history.db / '
            'local_favorite.db / cookie.db / comic_source）',
      );
    }

    // 解码层已经收集到的降级信息原样带给用户。
    warnings.addAll(package.warnings);

    // 认领放在落库**之前**：它只读包内存数据、没有任何副作用，先算出来，
    // 即便后面的生态全部失败，调用方也能拿到「已下载清单缺失」这个关键结论。
    final claimResult = _claimDownloadList(
      package,
      details: details,
      warnings: warnings,
      guideSaidHasDownloadList: guideSaidHasDownloadList,
      modeProcessesDownloads: modeProcessesDownloads,
    );

    // 顺序有讲究：先 cookie 与账号（小、快、失败影响小），再动用户可见的
    // 收藏 / 历史 / 图片收藏。任一步失败都只记 warning，不中断后续。
    await _runEcosystem('cookie', warnings, () async {
      await _importCookies(package, details, warnings);
    });
    await _runEcosystem('账号与自定义源', warnings, () async {
      await _importAccounts(package, details, warnings);
    });
    // 自定义源脚本（.js）单独一个生态，排在账号数据**之后**：`.data` 里的
    // 登录数据先落盘，源装上后第一次读到的就是已登录状态。这个生态失败只记
    // warning，不影响后面的收藏 / 历史 / 图片收藏。
    //
    // 用 _runEcosystem 包一层而不是直接 await：`_importSourceScripts` 内部已
    // 逐源 try/catch，但「逐源都兜住」不等于「整个生态兜住」（例如 JsSources
    // 静态状态在极端时序下抛错）。这里多一层，保证一处异常不会让后面三个
    // 用户可见生态全部跳过。
    var scriptOutcome = const _SourceScriptOutcome();
    await _runEcosystem('自定义源脚本', warnings, () async {
      scriptOutcome = await _importSourceScripts(package, details, warnings);
    });
    await _runEcosystem('收藏', warnings, () async {
      await _importFavorites(package, details, warnings);
    });
    await _runEcosystem('历史', warnings, () async {
      await _importHistories(package, details, warnings);
    });
    await _runEcosystem('图片收藏', warnings, () async {
      await _importImageFavorites(package, details, warnings);
    });

    return VeneraImportOutcome(
      ok: true,
      message: '导入完成',
      details: details,
      warnings: warnings,
      downloadListOutcome: claimResult.outcome,
      downloadListEntryCount: claimResult.entryCount,
      downloadList: claimResult.claim,
      jsSourcesInstalled: scriptOutcome.installed,
      jsSourcesSkipped: scriptOutcome.skipped,
      jsSourcesFailed: scriptOutcome.failed,
      jsSourcesConflicted: scriptOutcome.conflicted,
    );
  }

  /// 认领「已下载清单」收藏夹；只在引导说「我有下载」且模式要处理文件时查。
  ///
  /// 判定入口是 [decideVeneraDownloadListClaim]（纯函数，四种状态在那里定死）；
  /// 本函数只负责把状态翻译成 details/warnings 并读出条目。
  /// [VeneraPackage] 是纯内存数据，这里不需要 try/catch。
  static _DownloadListClaimResult _claimDownloadList(
    VeneraPackage package, {
    required List<String> details,
    required List<String> warnings,
    required bool guideSaidHasDownloadList,
    required bool modeProcessesDownloads,
  }) {
    final decision = decideVeneraDownloadListClaim(
      package.folderNames,
      guideSaidHasDownloadList: guideSaidHasDownloadList,
      modeProcessesDownloads: modeProcessesDownloads,
    );

    switch (decision.outcome) {
      case VeneraDownloadListOutcome.skipped:
      case VeneraDownloadListOutcome.notApplicable:
        // 静默：不写 details、不写 warnings。
        return _DownloadListClaimResult(outcome: decision.outcome);
      case VeneraDownloadListOutcome.missing:
        // 不中断导入，只标记缺失；调用方（UI）据此提示。
        details.add('未找到已下载清单收藏夹「$veneraDownloadListFolderName」');
        return _DownloadListClaimResult(outcome: decision.outcome);
      case VeneraDownloadListOutcome.matched:
        final folderName = decision.folderName;
        final claim = folderName == null
            ? null
            : readVeneraDownloadListEntries(package, folderName);
        if (claim == null) {
          // 理论上不可达：名字是从同一个 package.folders 里找出来的。保留分支
          // 是为了让「按名字找」与「按名字取」两个 API 的契约各自独立，而不是
          // 靠调用顺序保证。
          warnings.add('已下载清单收藏夹「$folderName」定位后读取失败');
          return const _DownloadListClaimResult(
            outcome: VeneraDownloadListOutcome.missing,
          );
        }
        if (claim.entries.isEmpty) {
          // 名字对了但夹是空的：用户建了夹却没把「已下载」加进去。这不算缺失
          // （清单存在），但必须告诉用户它没内容，否则后面「一条都没匹配上」
          // 会被误当成匹配 bug。
          warnings.add(
            '已下载清单收藏夹「$folderName」是空的，请先把已下载作品加进去',
          );
          return _DownloadListClaimResult(
            outcome: VeneraDownloadListOutcome.matched,
            claim: claim,
          );
        }
        details.add('已下载清单（收藏夹「$folderName」，${claim.entryCount} 条）');
        return _DownloadListClaimResult(
          outcome: VeneraDownloadListOutcome.matched,
          claim: claim,
        );
    }
  }

  /// 跑一个生态；失败只记 warning，不上抛。
  static Future<void> _runEcosystem(
    String label,
    List<String> warnings,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (e, stack) {
      LogManager.addLog(
        LogLevel.warning,
        'VeneraImport',
        '$label 导入失败：$e',
      );
      LogManager.addLog(LogLevel.warning, 'VeneraImport', '$stack');
      warnings.add('$label 导入失败：$e');
    }
  }

  // ── cookie ────────────────────────────────────────────────────────────────

  /// 分发 venera 的 `cookie.db` 到 5 个源库。
  ///
  /// 与 `.picadata` 的 `UserDataTransfer._importCookies` 刻意分开：
  /// 那条路径读的键是 `cookies.db`（复数，原项目口径）且只分发 4 个目标；
  /// venera 的键是 `cookie.db`（单数），且本仓多一个 Pixiv 专属库
  /// （`comic_source/pixiv_cookies.db`，见 `network/pixiv_network`）。
  static Future<void> _importCookies(
    VeneraPackage package,
    List<String> details,
    List<String> warnings,
  ) async {
    final raw = package.cookieBytes;
    if (raw == null) {
      details.add('跳过 cookie（包里没有 cookie.db）');
      return;
    }
    if (!_looksLikeSqlite(raw)) {
      warnings.add('cookie.db 无效（不是 SQLite 文件），已跳过');
      return;
    }

    final targets = <String>[
      p.join(App.dataPath, 'cookies.db'),
      p.join(App.dataPath, 'comic_source', 'eh_cookies.db'),
      p.join(App.dataPath, 'comic_source', 'jm_cookies.db'),
      p.join(App.dataPath, 'comic_source', 'komiic', 'cookies.db'),
      // venera 侧没有这一项，但 Pixiv 源在本仓用独立库；
      // 分发是安全的：CookieJar 按域过滤，不匹配的行不会被用到。
      p.join(App.dataPath, 'comic_source', 'pixiv_cookies.db'),
    ];
    for (final target in targets) {
      final out = File(target);
      await out.parent.create(recursive: true);
      await out.writeAsBytes(raw, flush: true);
    }
    details.add('cookie（分发到 ${targets.length} 个源库）');
    warnings.add('登录态需重启应用后生效');
  }

  /// 字节流是否是 SQLite 文件（前 16 字节魔数）。
  static bool _looksLikeSqlite(List<int> bytes) {
    const header = 'SQLite format 3\u0000';
    if (bytes.length < header.length) return false;
    for (var i = 0; i < header.length; i++) {
      if (bytes[i] != header.codeUnitAt(i)) return false;
    }
    return true;
  }

  // ── 账号与自定义源 ────────────────────────────────────────────────────────

  /// 写 `comic_source/*.data` 账号数据。
  ///
  /// ⚠️ 字段适配只在**能确认是 Pica 形态**时才做。venera 的 `.data` 结构由
  /// 各 JS 源自定，与 Pica 约定不同；无条件补 `token='logged_in'` 会造成
  /// 「界面显示已登录、实际请求全部失败」的假象，比不导入更糟。
  ///
  /// ⚠️ 只处理 `.data`。`.js` 是源脚本本身，由 [_importSourceScripts] 装载；
  /// 两者在解码期就已分开存放（`sourceData` / `sourceScripts`），这里不再需要
  /// 按扩展名过滤。
  static Future<void> _importAccounts(
    VeneraPackage package,
    List<String> details,
    List<String> warnings,
  ) async {
    var count = 0;
    for (final entry in package.sourceData.entries) {
      final baseName = p.basename(entry.key);
      if (!baseName.toLowerCase().endsWith('.data')) {
        // 解码层只把 `.data` 收进 sourceData；万一将来加别的前缀，这里守住
        // 「本函数只写账号数据」的契约，不让代码文件被当成 JSON 写盘。
        warnings.add('已跳过非账号数据文件：$baseName');
        continue;
      }
      // venera 侧 Komiic 是自定义源（大写 K），本仓是内置源（小写）。
      final outName = entry.key == 'comic_source/Komiic.data'
          ? 'komiic.data'
          : baseName;
      final key = outName.endsWith('.data')
          ? outName.substring(0, outName.length - '.data'.length)
          : outName;

      Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(entry.value, allowMalformed: true));
      } catch (_) {
        details.add('跳过 $baseName（不是有效 JSON）');
        continue;
      }
      if (decoded is! Map) {
        details.add('跳过 $baseName（顶层不是对象）');
        continue;
      }
      final json = Map<String, dynamic>.from(decoded);

      if (_looksLikePicaAccount(json)) {
        if (key == 'jm' && !json.containsKey('uid') && json['id'] != null) {
          json['uid'] = json['id'];
        }
        if (key == 'nhentai') {
          if (!json.containsKey('token')) {
            json['token'] = 'logged_in';
          }
          final name = json['name'];
          if (name is! String || name.trim().isEmpty) {
            json['name'] = 'Nhentai';
          }
        }
      } else {
        warnings.add('未识别为 Pica 形态（$baseName），按原样保存，'
            '可能需在对应源重新登录');
      }

      final out = File(p.join(App.dataPath, 'comic_source', outName));
      await out.parent.create(recursive: true);
      await out.writeAsString(jsonEncode(json), flush: true);
      count++;
    }
    if (count == 0) {
      details.add('跳过账号数据（包里没有 comic_source/*.data）');
      return;
    }
    details.add('账号数据（$count 个源）');
  }

  /// 装载 `comic_source/*.js` 自定义源脚本。
  ///
  /// ## 为什么要真的装，而不是只记 key
  ///
  /// venera 的自定义源就是 `.js` 文件本身。早先这里只从脚本里抠出 `key`
  /// 塞进 `sourceKeys`（供 `type` → 来源的 hashCode 反查），脚本字节被丢掉，
  /// 结果导入后来源列表里一个自定义源都没有——用户以为迁完了，实际全空。
  ///
  /// ## 三条硬约束
  ///
  /// 1. **不调 `init()`**（指源的 `runtimeFor` → 引擎初始化那条链路）：
  ///    38 个源 × 单次最长 20 秒超时 = 导入卡十几分钟（88 号 §5.3）。
  ///    这里只做**安装**（解析类名 → 临时引擎读元信息 → 写盘 → 登记索引），
  ///    引擎在源首次被使用时才建；这与 `JsSources.load()` 的「惰性装载」契约
  ///    一致，也保证导入完成后来源列表立刻可用（`install` 内部会通知
  ///    `onIndexChanged` 热注册进 `ComicSource.sources`）。
  /// 2. **不覆盖已有源**：传 `refuseExistingKey: true`。手工安装的语义是
  ///    「同名重装＝升级」，备份导入不能悄悄替换用户已调好的源，冲突要报出来
  ///    让用户自己决定。
  /// 3. **单个源失败不中断**：每个脚本独立 try/catch，失败只进结果列表。
  ///
  /// ## 装载前置状态
  ///
  /// `JsSources.install` 要求存储已初始化（`JsSources.load` 被调过），应用
  /// 正常启动流程里 `main()` 已经 `await ComicSource.init()` → `JsSources.load()`，
  /// 导入必然发生在其后。**本方法不做「存储未初始化就先 load」的兜底**：那样
  /// 打开应用时已有的 JS 源不会被重新登记，热注册也就装不进来源列表——用户
  /// 看到的仍是空列表，比明确报「存储未初始化」更糟。
  static Future<_SourceScriptOutcome> _importSourceScripts(
    VeneraPackage package,
    List<String> details,
    List<String> warnings,
  ) async {
    final scripts = package.sourceScripts;
    if (scripts.isEmpty) {
      details.add('跳过自定义源脚本（包里没有 comic_source/*.js）');
      return const _SourceScriptOutcome();
    }

    final skipped = <String>[];
    final failed = <String>[];
    final conflicted = <String>[];
    var installed = 0;
    // 本次导入已经装上的 key。用来把「包内同一源的多份文件」和「本机早有同 key
    // 源」区分开：venera 用户常有 `nhentai.js` + `nhentai(0..4).js` 这类同 key
    // 的多份拷贝（含损坏版本），把后几份报成「key 已被占用、保留原有源」会让用户
    // 以为自己机器上早有这个源——其实占用者就是刚装的那一份。
    final installedKeys = <String>{};

    // 装载前置检查：`JsSources.install` 在存储未初始化时**直接返回 null 且不调
    // onFailure**（sources.dart 的早退分支），调用方只会得到一句「原因未上报」。
    // 这里提前判一次，给出明确原因。正常启动流程不会命中（`main()` 已经
    // `await ComicSource.init()`），只有单测或启动未完成就触发导入时才会。
    final storageReady = JsSources.rootDir != null;

    for (final entry in scripts.entries) {
      final fileName = entry.key;
      final text = entry.value;

      // ① 空文件 / 不构成源：不算失败，是最常见的「包里带了个空壳」。
      final skipReason = _jsSourceSkipReason(text);
      if (skipReason != null) {
        skipped.add('$fileName：$skipReason');
        continue;
      }

      // ② 存储没准备好就别装：装了也只会得到 null，还会连打一串错误日志。
      //    挂在「失败」而不是「跳过」：用户该做的是重启后重导，不是丢掉这个源。
      final installer = installSourceForTesting;
      if (installer == null && !storageReady) {
        failed.add('$fileName：JS 源存储未初始化，本次未安装（重启应用后再导入）');
        continue;
      }

      // ③ 安装。用局部变量接住 onFailure 的原因——install 的既有契约是
      //    「吞错只返回 null」，只拿到 null 就只剩「安装失败」四个字，
      //    用户没法判断是语法错误还是引擎问题。
      //
      //    initialData 传该源自己的 `.data`（venera 的源数据）：安装器会把它逐键
      //    写进 `js_sources/<key>.data`，源的 `loadSetting` / `loadData` 才拿得到
      //    原有设置与登录态。⚠️ `_importAccounts` 把 `.data` 写在
      //    `comic_source/`（内置源的口径），JS 运行时读的是 `js_sources/`，
      //    两处不是同一份；不在这里带过去，源装上后等于全新未登录状态。
      final initialData = _initialDataForScript(text, fileName, package);
      Object? failure;
      String? installedKey;
      try {
        installedKey = await (installer ?? JsSources.install)(
          text,
          sourceUrl: 'venera 导入：$fileName',
          initialData: initialData,
          refuseExistingKey: true,
          onFailure: (error, stack) {
            failure = error;
          },
        );
      } on JsSourceKeyConflict catch (conflict) {
        // install 在任何写盘之前就抛了，被占用的那份脚本原封不动。
        if (installedKeys.contains(conflict.key)) {
          // 占用者就是本包刚装上的那一份：属于包内重复文件，不是用户的既有源。
          skipped.add('$fileName：与本包内已导入的源 key「${conflict.key}」重复，'
              '保留先装上的那份');
        } else {
          conflicted.add('$fileName：key「${conflict.key}」已被占用，保留原有源');
        }
        continue;
      } catch (error) {
        // install 自身理论上不抛（除冲突外），但引擎/插件在极端情况下的
        // 异常不能拖垮整个导入。
        failure = error;
      }

      if (installedKey != null) {
        installed++;
        installedKeys.add(installedKey);
        // 带上装出来的 key：文件名与 key 常常不同（venera 里 `nhentai.js`
        // 的 key 可能就是 `nhentai`，也常见文件名带后缀的版本号），
        // 用户要按 key 在来源列表里找它。
        details.add('自定义源 $fileName（key: $installedKey）');
        continue;
      }
      failed.add('$fileName：${_jsSourceErrorSummary(failure)}');
    }

    if (installed > 0) {
      details.add('自定义源脚本（成功 $installed 个，共 ${scripts.length} 个）');
    }
    if (skipped.isNotEmpty) {
      warnings.add('已跳过 ${skipped.length} 个自定义源脚本：${skipped.join('；')}');
    }
    if (failed.isNotEmpty) {
      warnings.add('${failed.length} 个自定义源安装失败：${failed.join('；')}');
    }
    if (conflicted.isNotEmpty) {
      warnings.add('${conflicted.length} 个自定义源的 key 已存在，已保留原有源、'
          '未覆盖：${conflicted.join('；')}');
    }
    if (installed == 0 && skipped.isEmpty && failed.isEmpty &&
        conflicted.isEmpty) {
      // 不可达兜底：高亮「一个都没装」而不是让用户面对空列表。
      warnings.add('自定义源脚本一个都没装上（共 ${scripts.length} 个）');
    }

    return _SourceScriptOutcome(
      installed: installed,
      skipped: List<String>.unmodifiable(skipped),
      failed: List<String>.unmodifiable(failed),
      conflicted: List<String>.unmodifiable(conflicted),
    );
  }

  /// 取某个源脚本对应的 `.data`（venera 的源数据），作为安装期的初始数据。
  ///
  /// 匹配规则：先按脚本里声明的 `key`（venera 的 `.data` 文件名就是 key），
  /// 取不到再退回「脚本文件名去扩展名」。两步都不命中返回 null（源没有数据
  /// 文件是正常情况，不是错误）。
  ///
  /// ⚠️ 解析失败静默返回 null：同一个文件在 [_importAccounts] 里已经会给出
  /// 「跳过 xx（不是有效 JSON）」，这里再报一次只是重复噪音。
  ///
  /// ⚠️ `.data` 的键在包里是 `comic_source/<文件名>`（含前缀），这里按前缀拼
  /// 完整键查 `sourceData`，不要只按文件名查——否则永远查不到。
  static Map<String, dynamic>? _initialDataForScript(
    String jsText,
    String fileName,
    VeneraPackage package,
  ) {
    final key = extractVeneraJsSourceKey(jsText) ?? _withoutFileExtension(fileName);
    if (key.isEmpty) return null;
    final raw = package.sourceData['comic_source/$key.data'];
    if (raw == null) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(raw, allowMalformed: true));
    } catch (_) {
      return null;
    }
    return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
  }

  /// 文件名去扩展名（`nhentai.js` → `nhentai`）。
  static String _withoutFileExtension(String fileName) {
    final dot = fileName.lastIndexOf('.');
    return dot <= 0 ? fileName : fileName.substring(0, dot);
  }

  /// 脚本**在安装之前**就能判定的「不构成一个源」的原因；可安装时返回 null。
  ///
  /// 为什么要在装之前判：`JsSources.install` 对这两种情况只返回 null + 记日志，
  /// 导入侧拿不到「是空文件」和「是语法错误」的区别，而这两种对用户的处置
  /// 完全不同（前者忽略即可，后者说明包里的源坏了）。
  static String? _jsSourceSkipReason(String jsText) {
    if (jsText.trim().isEmpty) return '空文件';
    // 与 `JsSources.install` 的类名解析规则保持一致（正则同源，见 sources.dart
    // 的 `_classNameOf`）：venera 的源不导出任何东西，只能静态找。
    if (!_jsSourceClassPattern.hasMatch(jsText)) {
      return '脚本里找不到 extends ComicSource 的类，不是可安装的源';
    }
    return null;
  }

  /// 把安装异常压成一行摘要给用户看：去掉堆栈、压掉换行、截断超长部分。
  static String _jsSourceErrorSummary(Object? error) {
    if (error == null) {
      // install 只在「key 为空」这一条分支上返回 null 且不回调 onFailure
      // （存储未初始化与找不到类名这两条已在调用前拦下，见 _jsSourceSkipReason
      // 与 storageReady）。所以这里能给出具体原因而不是含糊的「未上报」。
      return '安装失败（源未声明 key，详见日志）';
    }
    final text = '$error'.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return '安装失败（原因为空，见日志）';
    const maxLength = 200;
    return text.length <= maxLength ? text : '${text.substring(0, maxLength)}…';
  }

  /// Pica 形态判据：顶层同时有 `account` 与 `name`，且没有 JS 源侧特征字段。
  static bool _looksLikePicaAccount(Map<String, dynamic> json) {
    return json.containsKey('account') &&
        json.containsKey('name') &&
        !json.containsKey('dataKey') &&
        !json.containsKey('savedAt');
  }

  // ── 来源类型索引（type → 源标识）──────────────────────────────────────────

  /// 把一次成功映射登记进本次导入的索引写入批次。
  ///
  /// 为什么要登记**多个形态**：落库的 `type` 是哈希、不可逆，源卸载后只能靠
  /// `SourceTypeIndex` 反查。同一个源在本仓会出现好几种落库形态，少登记一种，
  /// 那种形态的数据在源卸载后就会又退化成数字：
  /// - `mapping.type`：venera 映射形态（历史行直接写它；收藏在源未装时也写它）；
  /// - 裸 key 的哈希：`storageTypeOf` 对「已装源」归一后的形态，也是下载侧
  ///   `CustomDownloadedItem.sourceKey.hashCode` 的形态；
  /// - `custom_js_<key>` 的哈希：本仓 JS 源页面写历史/收藏用的形态；
  /// - 收藏落库经 `storageTypeOf` 归一后的形态（已装源时通常就是裸 key 哈希）。
  ///
  /// 用户实测到的 `823512256` 正是「装源状态下导入收藏 → 被归一成裸 key 哈希」
  /// 的结果，不登记这个形态，验收要求「导入后收藏显示源名」就达不到。
  ///
  /// 撞内置枚举值（0~9 那批）的形态直接跳过：内置源的语义由固定表定义，
  /// 索引里出现同号记录会把内置源误判成自定义源。碰撞概率极低，跳过也比
  /// 静默改错源安全。
  static void _collectSourceTypeRecords({
    required Map<int, SourceTypeRecord> writes,
    required VeneraPackage package,
    required VeneraTypeMapping mapping,
  }) {
    final sourceKey = mapping.sourceKey;
    final type = mapping.type;
    if (sourceKey == null || type == null || mapping.isBuiltin) return;
    final bareKey = ComicSourceTypeRegistry.normalizeSourceKey(sourceKey);
    if (bareKey.isEmpty) return;
    final record = SourceTypeRecord(
      sourceKey: bareKey,
      displayName: _sourceDisplayName(package, sourceKey),
    );
    void put(int candidate) {
      if (_isReservedBuiltinType(candidate)) return;
      writes[candidate] = record;
    }

    put(type);
    put(bareKey.hashCode);
    put('$jsSourceKeyPrefix$bareKey'.hashCode);
    put(ComicSourceTypeRegistry.storageTypeOf(
      SourceTypeDomain.favorite,
      type,
    ));
  }

  /// 取索引里要记的显示名：包内 `.js` 的 `name` → 源 key。
  ///
  /// [mappingSourceKey] 是映射层给的形态（`custom_<key>` / `custom_<key>_2`），
  /// 名字表按裸 key 索引，所以先归一。撞枚举值的回退形态 `custom_<key>_2`
  /// 再尝试去掉 `_2` 找名字 —— 它的显示名属于真实源，不该显示成 `wnacg_2`。
  static String _sourceDisplayName(
    VeneraPackage package,
    String mappingSourceKey,
  ) {
    final bareKey =
        ComicSourceTypeRegistry.normalizeSourceKey(mappingSourceKey);
    final candidates = <String>[
      mappingSourceKey,
      bareKey,
      if (bareKey.endsWith('_2')) bareKey.substring(0, bareKey.length - 2),
    ];
    for (final candidate in candidates) {
      final name = package.sourceKeyNames[candidate]?.trim();
      if (name != null && name.isNotEmpty) return name;
    }
    // 提不到名字（包里只有 .data、或源没写 name）：显示 key 也比显示哈希数字好。
    return bareKey;
  }

  /// 该 type 是否是内置枚举值（收藏/历史任一侧）；索引不碰这些槽位。
  static bool _isReservedBuiltinType(int type) =>
      _isBuiltinEnumType(SourceTypeDomain.favorite, type) ||
      _isBuiltinEnumType(SourceTypeDomain.history, type);

  static bool _isBuiltinEnumType(SourceTypeDomain domain, int type) =>
      ComicSourceTypeRegistry.builtinSourceKeyOf(domain, type) != null;

  /// 把本次导入收集到的 type→源 记录批量写进持久化索引。
  ///
  /// 失败只记日志：索引是展示/降级的辅助信息，不能让「用户数据已经落库成功」
  /// 的导入被标成失败。写完清一次解析缓存，本次导入的收藏/历史立刻能显示源名。
  static Future<void> _persistSourceTypeIndex(
    Map<int, SourceTypeRecord> writes,
  ) async {
    if (writes.isEmpty) return;
    try {
      await SourceTypeIndex.recordAll(writes);
      ComicSourceTypeRegistry.invalidateCaches();
      LogManager.addLog(
        LogLevel.info,
        'VeneraImport',
        '来源类型索引：登记 ${writes.length} 个 type→源标识',
      );
    } catch (error) {
      LogManager.addLog(
        LogLevel.warning,
        'VeneraImport',
        '来源类型索引写入失败：$error',
      );
    }
  }

  // ── 收藏 ──────────────────────────────────────────────────────────────────

  /// 导入收藏夹。
  ///
  /// ⚠️ 必须走 [LocalFavoriteGroupService] 而不是直接 INSERT：它负责分组元数据、
  /// 快照发布与封面属主同步，绕过会留下「有行但 UI 看不到」的脏数据。
  ///
  /// ⚠️ [LocalFavoriteGroupService.addComicsToFoldersAsync] 内部是
  /// folders × comics 的**笛卡尔积**，所以必须一个夹调一次，不能把多个夹
  /// 连同全部条目一起传进去。
  static Future<void> _importFavorites(
    VeneraPackage package,
    List<String> details,
    List<String> warnings,
  ) async {
    if (package.folders.isEmpty) {
      details.add('跳过收藏（包里没有收藏夹）');
      return;
    }

    final service = LocalFavoriteGroupService.instance;
    const reserved = <String>{'folder_sync', 'folder_order', 'folder_meta'};
    final createdFolders = <String>[];
    var importedItems = 0;
    // 本次导入收集到的 type→源 记录，最后统一落盘（见 _persistSourceTypeIndex）。
    final indexWrites = <int, SourceTypeRecord>{};
    // 来源无法识别的条目：**照常落库**，只汇总一条 warning（逐条报会把 warnings 刷爆）。
    var unknownSourceItems = 0;
    final unknownSourceReasons = <String>[];
    const maxReportedReasons = 3;

    for (final folder in package.folders) {
      final name = folder.name.trim();
      if (name.isEmpty ||
          name.toLowerCase().startsWith('sqlite_') ||
          reserved.contains(name.toLowerCase())) {
        warnings.add('跳过收藏夹「${folder.name}」（保留名或空名）');
        continue;
      }

      // 已存在同名夹就复用；createFolder 在重名时会抛，这里吞掉即可。
      try {
        await service.createFolder(name);
        createdFolders.add(name);
      } catch (_) {
        // 已存在（或组内命名冲突）→ 复用既有夹，不重建、不改序。
      }

      final items = <FavoriteItem>[];
      for (final it in folder.items) {
        final mapping = mapVeneraFavoriteType(it.type, package.sourceKeys);
        final type = mapping.type;
        if (type == null) {
          // 不可达：mapVeneraFavoriteType 现在失败也保留 venera 原始 type。
          // 留这个分支只为「万一将来又改回 null」时不静默丢行（宁可留 warning）。
          warnings.add(
            '收藏夹「$name」有一条无法确定类型被跳过：${mapping.skipReason ?? '未知来源'}',
          );
          continue;
        }
        if (mapping.isUnknownSource) {
          // 关键：**不 continue**。本机没装这个源不等于这条收藏该被丢掉 ——
          // 保留 venera 原始 type 落库，显示成「未知来源」，装源/重导后可恢复。
          unknownSourceItems++;
          if (unknownSourceReasons.length < maxReportedReasons &&
              mapping.skipReason != null) {
            unknownSourceReasons.add(mapping.skipReason!);
          }
        } else {
          _collectSourceTypeRecords(
            writes: indexWrites,
            package: package,
            mapping: mapping,
          );
        }
        items.add(
          FavoriteItem(
            target: it.id,
            name: it.name,
            coverPath: it.coverPath,
            author: it.author,
            type: FavoriteType(type),
            tags: it.tags,
          ),
        );
      }
      if (items.isEmpty) continue;

      try {
        await service.addComicsToFoldersAsync(<String>[name], items);
        importedItems += items.length;
      } catch (e) {
        warnings.add('收藏夹「$name」写入失败：$e');
      }
    }

    if (unknownSourceItems > 0) {
      final reasonSuffix = unknownSourceReasons.isEmpty
          ? ''
          : '：${unknownSourceReasons.join('；')}';
      warnings.add(
        '$unknownSourceItems 条收藏的来源无法识别，已全部保留并显示为「未知来源」'
        '（装好对应源或导入带该源 .js 的包后可恢复）$reasonSuffix',
      );
    }
    await _persistSourceTypeIndex(indexWrites);

    // 只给**新建**的夹写序。把复用的夹一起传会改掉用户既有的收藏夹排序。
    if (createdFolders.isNotEmpty) {
      final order = <String, int>{};
      for (var i = 0; i < package.folders.length; i++) {
        final name = package.folders[i].name.trim();
        if (createdFolders.contains(name)) {
          order[name] = i;
        }
      }
      try {
        await service.updateOrder(order);
      } catch (e) {
        warnings.add('收藏夹排序写入失败：$e');
      }
    }

    details.add('收藏（${package.folders.length} 个收藏夹，'
        '${createdFolders.length} 个新建，$importedItems 条作品）');
  }

  // ── 历史 ──────────────────────────────────────────────────────────────────

  /// 导入阅读历史。
  ///
  /// ⚠️ 不能复用 `HistoryManager.addHistory`（已存在时只改 `time`，不覆盖进度）
  /// 或 `saveReadHistory`（不 INSERT），必须自建条件 upsert。
  ///
  /// ⚠️ 包内 `time` **早于**本机时保留本机行：用户在本仓读过更新的进度，
  /// 不能被一个旧包回退。
  ///
  /// 历史屏障（计划 126 §10.5 追补）：整批自定义 upsert 是历史表的直接
  /// SQL 写入，必须在 `runPreArmOperation` 许可内执行，不能绕过屏障。
  /// - barrier idle 且无 journal：本次导入计入在飞操作，随后
  ///   `acquireMergeWriter` 会等它结束再备份，不会并发写；
  /// - armed/writerHeld/draining/journal pending：直接失败（HistoryWriteBlocked，
  ///   由 `_runEcosystem` 记 warning），不排队、不写任何行；
  /// - 已完成的旧→新 alias 在事务内调用 `resolveWriteTarget` 传递解析，写入
  ///   最终 newTarget；冲突/未处理旧 target 会拒绝整批并回滚。
  static Future<void> _importHistories(
    VeneraPackage package,
    List<String> details,
    List<String> warnings,
  ) async {
    if (package.histories.isEmpty) {
      details.add('跳过历史（包里没有阅读历史）');
      return;
    }
    await HistoryWriteBarrier.instance.runPreArmOperation<void>(() async {
      HistoryManager().ensureWritableForDirectWrite();
      await _importHistoriesInBarrier(package, details, warnings);
    });
  }

  /// 真正执行 Venera 历史 upsert；只在 `_importHistories` 的屏障许可内调用。
  static Future<void> _importHistoriesInBarrier(
    VeneraPackage package,
    List<String> details,
    List<String> warnings,
  ) async {
    final db = HistoryManager().database;
    var inserted = 0;
    var updated = 0;
    var skipped = 0;
    // 本批要写进持久化索引的 type→源 记录（事务外统一落盘）。
    final indexWrites = <int, SourceTypeRecord>{};
    // 来源无法识别的行：照常落库，只汇总一条 warning。
    var unknownSourceRows = 0;
    final unknownSourceReasons = <String>[];
    const maxReportedReasons = 3;

    db.execute('BEGIN IMMEDIATE');
    try {
      for (final row in package.histories) {
        final mapping = mapVeneraHistoryType(row.type, package.sourceKeys);
        final type = mapping.type;
        if (type == null) {
          // 不可达，理由同 _importFavorites：失败也保留原始 type，不丢行。
          warnings.add('历史「${row.title}」有一条无法确定类型被跳过：'
              '${mapping.skipReason ?? '未知来源'}');
          skipped++;
          continue;
        }
        if (mapping.isUnknownSource) {
          // 关键：**不 continue**。来源不明也要落库，用户数据不能因为
          // 「本机没装这个源」而永久丢失。
          unknownSourceRows++;
          if (unknownSourceReasons.length < maxReportedReasons &&
              mapping.skipReason != null) {
            unknownSourceReasons.add(mapping.skipReason!);
          }
        } else {
          _collectSourceTypeRecords(
            writes: indexWrites,
            package: package,
            mapping: mapping,
          );
        }

        final readEpisode = _normalizeReadEpisode(row.readEpisode);
        // 已完成合并留下的 alias 必须传递解析到最终 target：既不更新/新建
        // 旧 target 孤儿行，也不因旧包 target 与最终行不同而误判成新行。
        final target = HistoryWriteBarrier.instance.resolveWriteTarget(row.id);
        final existing = db.select(
          'SELECT time, readEpisode FROM history WHERE target = ?',
          <Object?>[target],
        );

        if (existing.isEmpty) {
          db.execute(
            'INSERT INTO history(target, title, subtitle, cover, time, type, '
            'ep, page, readEpisode, max_page) VALUES(?,?,?,?,?,?,?,?,?,?)',
            <Object?>[
              target,
              row.title,
              row.subtitle,
              row.cover,
              row.time,
              type,
              row.ep,
              row.page,
              readEpisode,
              row.maxPage > 0 ? row.maxPage : null,
            ],
          );
          inserted++;
          continue;
        }

        final localTime = existing.first['time'] as int? ?? 0;
        if (row.time < localTime) {
          // 旧包不能回退本机更新的进度。
          skipped++;
          continue;
        }

        final merged = _mergeReadEpisode(
          existing.first['readEpisode'] as String?,
          readEpisode,
        );
        db.execute(
          'UPDATE history SET title = ?, subtitle = ?, cover = ?, time = ?, '
          'type = ?, ep = ?, page = ?, readEpisode = ?, '
          'max_page = COALESCE(?, max_page) WHERE target = ?',
          <Object?>[
            row.title,
            row.subtitle,
            row.cover,
            row.time,
            type,
            row.ep,
            row.page,
            merged,
            // 包内没有有效 max_page 时传 null，交给 COALESCE 保留本机值 —
            // 绝不用 NULL 覆盖用户已有的 max_page。
            row.maxPage > 0 ? row.maxPage : null,
            target,
          ],
        );
        updated++;
      }
      db.execute('COMMIT');
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {
        // 回滚失败说明事务已不在活动状态，交给上层记 warning。
      }
      rethrow;
    }

    if (unknownSourceRows > 0) {
      final reasonSuffix = unknownSourceReasons.isEmpty
          ? ''
          : '：${unknownSourceReasons.join('；')}';
      warnings.add(
        '$unknownSourceRows 条历史的来源无法识别，已全部保留并显示为「未知来源」'
        '（装好对应源或导入带该源 .js 的包后可恢复）$reasonSuffix',
      );
    }
    await _persistSourceTypeIndex(indexWrites);
    details.add('历史（新增 $inserted，更新 $updated，跳过 $skipped）');
  }

  /// 把 venera 的 `readEpisode` 归一成纯数字集合的逗号串。
  ///
  /// venera 存的是形如 `1-2,3` 的区间描述，本仓存的是章节号集合，因此每项若
  /// 含 `-` 取最后一段。空值返回空串（DB 列可空但空串更安全，避免 UI 判空）。
  static String _normalizeReadEpisode(String? raw) {
    return _readEpisodeSet(raw).join(',');
  }

  /// 本机与包内的已读集合取并集后返回逗号串。
  static String _mergeReadEpisode(String? local, String incoming) {
    final merged = <String>{..._readEpisodeSet(local), ..._readEpisodeSet(incoming)};
    return merged.join(',');
  }

  static Set<String> _readEpisodeSet(String? raw) {
    if (raw == null || raw.trim().isEmpty) return <String>{};
    final result = <String>{};
    for (final part in raw.split(',')) {
      var piece = part.trim();
      if (piece.isEmpty) continue;
      final dash = piece.lastIndexOf('-');
      if (dash >= 0) {
        piece = piece.substring(dash + 1).trim();
      }
      if (piece.isNotEmpty) result.add(piece);
    }
    return result;
  }

  // ── 图片收藏 ──────────────────────────────────────────────────────────────

  /// 导入图片收藏。
  ///
  /// ## 行粒度转换
  ///
  /// venera 是**每作品一行**、把章节与图片列表塞进 `image_favorites_ep` 的
  /// JSON；本仓是**每张图一行**（主键 `(id, ep, page)`）。这里负责展开。
  ///
  /// ## 为什么用 `INSERT OR IGNORE`
  ///
  /// `REPLACE` 会把用户在本仓已收藏的同位置图片的 `cover`（真实图片路径）
  /// 覆盖成空串，等于毁掉用户的本地引用。`IGNORE` 只补缺失行。
  ///
  /// 该表与历史表同在 history.db，合并历史阶段不得并发写它：整批写入包在
  /// `runPreArmOperation` 里（idle 时计入在飞，writer 会等；busy/journal
  /// pending 时拒绝），不在这里等待屏障以免同步导入接口悬挂/死锁。
  /// image_favorites.id 不参与历史 target alias 映射（计划 §9 只映射 history）。
  static Future<void> _importImageFavorites(
    VeneraPackage package,
    List<String> details,
    List<String> warnings,
  ) async {
    if (package.imageFavorites.isEmpty) {
      details.add('跳过图片收藏（包里没有）');
      return;
    }
    await HistoryWriteBarrier.instance.runPreArmOperation<void>(() async {
      HistoryManager().ensureWritableForDirectWrite();
      await _importImageFavoritesInBarrier(package, details, warnings);
    });
  }

  /// 真正执行 Venera 图片收藏的批量 `INSERT OR IGNORE`；只在许可内调用。
  static Future<void> _importImageFavoritesInBarrier(
    VeneraPackage package,
    List<String> details,
    List<String> warnings,
  ) async {
    final db = HistoryManager().database;
    final before = _countImageFavorites(db);
    var attempted = 0;

    db.execute('BEGIN IMMEDIATE');
    try {
      for (final row in package.imageFavorites) {
        Object? decoded;
        try {
          decoded = jsonDecode(row.imageFavoritesEp);
        } catch (_) {
          warnings.add('图片收藏「${row.title}」跳过：章节数据不是有效 JSON');
          continue;
        }
        if (decoded is! List) {
          warnings.add('图片收藏「${row.title}」跳过：章节数据不是列表');
          continue;
        }

        // venera 的 image_favorites 用 source_key 字符串标识来源；
        // 本仓需要的是它对应的 key（内置源或 custom_<key>）。
        final mapping = mapVeneraHistoryType(
          row.sourceKey.hashCode,
          package.sourceKeys,
        );
        final sourceKey = mapping.sourceKey ?? row.sourceKey;

        for (final epObj in decoded) {
          if (epObj is! Map) continue;
          final rawEp = epObj['ep'];
          // venera 口径（`venera/lib/utils/data.dart`）：ep == 0 视为第 1 话。
          final ep = (rawEp is int && rawEp != 0) ? rawEp : 1;
          final images = epObj['imageFavorites'];
          if (images is! List) continue;

          for (final img in images) {
            if (img is! Map) continue;
            final rawPage = img['page'];
            final page = rawPage is int
                ? rawPage
                : int.tryParse('${rawPage ?? ''}') ?? 0;
            // page 是 1-based，<= 0 说明数据损坏；同值搬运，不做 ±1。
            if (page <= 0) continue;

            attempted++;
            db.execute(
              'INSERT OR IGNORE INTO image_favorites'
              '(id, title, cover, ep, page, other) VALUES(?,?,?,?,?,?)',
              <Object?>[
                row.id,
                row.title,
                // 空串合法（列是 TEXT NOT NULL，只禁 NULL）；UI 对空路径有占位
                // 分支。真实路径回填依赖后续的「已下载扫描」计划。
                '',
                ep,
                page,
                jsonEncode(<String, dynamic>{
                  'sourceKey': sourceKey,
                  'imageKey': img['imageKey'] ?? '',
                  'eid': epObj['eid'] ?? '',
                  'epName': epObj['epName'] ?? '',
                  'author': row.author,
                  'maxPage': epObj['maxPage'] ?? 1,
                  'veneraImport': true,
                }),
              ],
            );
          }
        }
      }
      db.execute('COMMIT');
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {
        // 同上：回滚失败交给上层记 warning。
      }
      rethrow;
    }

    final added = _countImageFavorites(db) - before;
    if (added > 0) {
      // 批量写完再统一通知：逐行通知会让页面在导入过程中反复重建。
      ImageFavoriteManager.notifyImported();
    }
    details.add('图片收藏（尝试 $attempted 张，新增 $added 张，'
        '已存在 ${attempted - added} 张）');
  }

  static int _countImageFavorites(Database db) {
    final rows = db.select('SELECT COUNT(*) AS c FROM image_favorites');
    if (rows.isEmpty) return 0;
    final value = rows.first['c'];
    return value is int ? value : int.tryParse('$value') ?? 0;
  }
}

/// 自定义源安装函数的签名，与 [JsSources.install] 一致（`initialData` 供以后
/// 从包里带初始数据时用，当前导入不传）。
typedef JsSourceInstaller = Future<String?> Function(
  String jsText, {
  String? sourceUrl,
  Map<String, dynamic>? initialData,
  bool refuseExistingKey,
  void Function(Object error, StackTrace stack)? onFailure,
});

/// 自定义源脚本的装载结果（[VeneraImportService._importSourceScripts] 内部用）。
///
/// 为什么分四档而不是一个「成功/失败」布尔：用户看到这些信息时要做的动作完全
/// 不同——跳过＝包里那个文件没用；失败＝源本身有问题，可以回头找作者要新版本；
/// 冲突＝本机已经有了，**什么都没坏**（最容易被误读成导入失败的一档）。
class _SourceScriptOutcome {
  const _SourceScriptOutcome({
    this.installed = 0,
    this.skipped = const <String>[],
    this.failed = const <String>[],
    this.conflicted = const <String>[],
  });

  final int installed;
  final List<String> skipped;
  final List<String> failed;
  final List<String> conflicted;
}

/// 脚本里是否声明了一个 `extends ComicSource` 的类。
///
/// 与 `lib/comic_source/js_source/sources.dart` 的 `_classNameOf` 用同一形状的
/// 正则：两边必须一致，否则会出现「导入判定可装、安装器判定不可装」的分裂
/// （结果就是源既没装上、也没进 skipped，只剩一条含糊的失败记录）。
final RegExp _jsSourceClassPattern =
    RegExp(r'class\s+\w+\s+extends\s+ComicSource');

/// 认领的中间结果：状态 + 条目。`missing` / `skipped` / `notApplicable` 时
/// [claim] 为 null。
class _DownloadListClaimResult {
  const _DownloadListClaimResult({required this.outcome, this.claim});

  final VeneraDownloadListOutcome outcome;
  final VeneraDownloadListClaim? claim;

  int get entryCount => claim?.entryCount ?? 0;
}

/// [VeneraImportService.import] 的结果。
///
/// 刻意不复用 `UserDataTransferResult`：后者定义在 `user_data_transfer.dart`，
/// 本文件若反向依赖会形成循环 import。由调用方转成对外的结果类型。
class VeneraImportOutcome {
  const VeneraImportOutcome({
    required this.ok,
    required this.message,
    this.details = const <String>[],
    this.warnings = const <String>[],
    this.downloadListOutcome = VeneraDownloadListOutcome.skipped,
    this.downloadListEntryCount = 0,
    this.downloadList,
    this.jsSourcesInstalled = 0,
    this.jsSourcesSkipped = const <String>[],
    this.jsSourcesFailed = const <String>[],
    this.jsSourcesConflicted = const <String>[],
  });

  final bool ok;
  final String message;
  final List<String> details;
  final List<String> warnings;

  /// 「已下载清单」认领状态；默认 [VeneraDownloadListOutcome.skipped]
  /// （没有走 venera 引导的调用方即视为不关心）。
  final VeneraDownloadListOutcome downloadListOutcome;

  /// 认领到的条目数；只有 [downloadListOutcome] 为 matched 时才可能非 0。
  final int downloadListEntryCount;

  /// 认领到的清单本体（含夹名与逐条引用），供匹配阶段使用；未认领到为 null。
  final VeneraDownloadListClaim? downloadList;

  /// 本次装进 `JsSources` 的自定义源数量（见
  /// [UserDataTransferResult.jsSourcesInstalled] 的说明；本层不反向依赖
  /// `user_data_transfer.dart`，所以这里只是镜像字段）。
  final int jsSourcesInstalled;

  /// 被跳过的源脚本，`文件名：原因`；文件本身不构成一个源时才进这里。
  final List<String> jsSourcesSkipped;

  /// 安装失败的源脚本，`文件名：错误摘要`。
  final List<String> jsSourcesFailed;

  /// 因 key 已被占用而保留原有源的脚本，`文件名：说明`。
  final List<String> jsSourcesConflicted;
}
